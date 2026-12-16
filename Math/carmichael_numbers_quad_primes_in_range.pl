#!/usr/bin/env perl

use v5.36;
use strict;
use warnings;
use Config;

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

# Mathematical reductions used throughout the search:
#
# * Since the four offsets are all > 5, one of them would be divisible by 3
#   unless 3 | c, and one would be divisible by 5 unless 5 | c.  Thus 15 | c.
# * Korselt gives 4 | c-1 (because 5 | c), hence c == 45 (mod 60).
# * For every prime p | c, p-1 | c-1 and gcd(c-1,15)=1.  Hence p != 1
#   (mod 3), p != 1 (mod 5); for p > 5 this means p == 2 (mod 3) and
#   p != 1 (mod 5).  The smallest possible four-factor product is 5865.
#
# The wide-range search constructs the prime factors in increasing order and
# maintains L = lcm(p_i-1).  The final two factors are found from Korselt
# congruences, rather than factoring candidate c values.

# ---------------------------------------------------------------------------
# Constants & GMP helpers
# ---------------------------------------------------------------------------

use constant {
              HAS_64BIT_GMP  => ((($Config{longsize} // 4) >= 8 && (eval { Math::GMPz::GMP_LIMB_BITS() } // 32) >= 64) ? 1 : 0),
              SIEVE_CAP      => 150_000_000,    # Upper bound for the precomputed prime list
              D_METHOD_LIMIT => 1_500_000,      # Use the divisor tail solver when m is this small
              NARROW_SPAN    => 100_000_000,    # Use the direct CRT wheel for short intervals
              MIN_CANDIDATE  => 5865,           # 3 * 5 * 17 * 23 (smallest product of 4 valid primes)
             };

sub parse_big_int ($str) {
    die "Invalid integer '$str'\n" if !defined($str);
    $str =~ s/^\s+|\s+$//g;
    if ($str =~ /\A([+-]?\d+)\^(\d+)\z/) {
        my ($base, $exp) = ($1, $2);
        my $z = Rmpz_init();
        Rmpz_set_str($z, $base, 10);
        Rmpz_pow_ui($z, $z, $exp);
        return $z;
    }
    if ($str =~ /\A([+-]?\d+)[eE]\+?(\d+)\z/) {
        my ($mant, $exp) = ($1, $2);
        my $z = Rmpz_init();
        Rmpz_ui_pow_ui($z, 10, $exp);
        my $m = Rmpz_init();
        Rmpz_set_str($m, $mant, 10);
        Rmpz_mul($z, $z, $m);
        return $z;
    }
    die "Invalid decimal integer '$str'\n" if $str !~ /\A[+-]?\d+\z/;
    $str =~ s/\A\+//;
    my $z = Rmpz_init();
    Rmpz_set_str($z, $str, 10);
    return $z;
}

sub z_string ($z) {
    return Rmpz_get_str($z, 10);
}

sub z_set_uv ($z, $u) {
    if (HAS_64BIT_GMP || $u <= 0xFFFFFFFF) {
        Rmpz_set_ui($z, $u);
    }
    else {
        Rmpz_set_str($z, "$u", 10);
    }
}

sub z_mul_uv ($z, $src, $u) {
    if (HAS_64BIT_GMP || $u <= 0xFFFFFFFF) {
        Rmpz_mul_ui($z, $src, $u);
    }
    else {
        state $tmp = Rmpz_init();
        Rmpz_set_str($tmp, "$u", 10);
        Rmpz_mul($z, $src, $tmp);
    }
}

sub parse_nonnegative_native ($name, $value) {
    die "$name must be a non-negative integer\n"
      if !defined($value) || $value !~ /\A\d+\z/;
    my $z = parse_big_int($value);
    die "$name is too large for a native unsigned integer\n"
      if !Rmpz_fits_ulong_p($z);
    return Rmpz_get_ui($z);
}

sub next_valid_prime ($p) {
    do { $p = next_prime($p) } while ($p % 3 != 2) || ($p % 5 == 1);
    return $p;
}

# Generate all divisors u <= u_max of (m - 1) * (m + d) using pre-factored (m - 1).
sub divisors_bounded ($f_mm1, $mn_plus_d, $u_max) {
    my %exp = map { $_->[0] => $_->[1] } @$f_mm1;
    for my $pe (factor_exp($mn_plus_d)) {
        $exp{$pe->[0]} += $pe->[1];
    }
    my @divs = (1);
    for my $pr (sort { $a <=> $b } keys %exp) {
        last if $pr > $u_max;
        my $e       = $exp{$pr};
        my $cur_len = scalar(@divs);
        my $p_pow   = 1;
        for (1 .. $e) {
            $p_pow *= $pr;
            last if $p_pow > $u_max;
            for (my $j = 0 ; $j < $cur_len ; ++$j) {
                my $nd = $divs[$j] * $p_pow;
                push @divs, $nd if $nd <= $u_max;
            }
        }
    }
    return \@divs;
}

# ---------------------------------------------------------------------------
# Precomputed residue bit-tables for c = m * q
# ---------------------------------------------------------------------------

my ($MOD1, $TAB1, $MOD2, $TAB2, $MOD3, $TAB3, $MOD4, $TAB4);
my ($Z_TEST, $Z_CM1);

sub init_tables () {
    return if defined $TAB1;

    $Z_TEST = Rmpz_init();
    $Z_CM1  = Rmpz_init();

    my $build = sub (@primes) {
        my $period = 1;
        $period *= $_ for @primes;
        my $combined;
        for my $p (@primes) {
            my %bad = map { ($_ % $p) => 1 } (-4, -2, 2, 4);
            $bad{0} = 1 if ($p % 3 == 1) || ($p % 5 == 1);
            my @ok  = grep { !$bad{$_} } 0 .. $p - 1;
            my $pat = "\0" x $p;
            substr($pat, $_, 1, "\1") for @ok;
            my $tiled = $pat x ($period / $p);
            $combined = defined($combined) ? ($combined &. $tiled) : $tiled;
        }
        return ($period, pack('b*', $combined));
    };

    ($MOD1, $TAB1) = $build->(7, 11, 13, 17, 19, 23);
    ($MOD2, $TAB2) = $build->(29, 31, 37, 41, 43);
    ($MOD3, $TAB3) = $build->(47, 53, 59, 61);
    ($MOD4, $TAB4) = $build->(67, 71, 73, 79);
}

# Cheap combined wheel test for the four offsets.  For a sieve prime p,
# c mod p is rejected when one of c-4,c-2,c+2,c+4 is 0 mod p.  If p == 1
# mod 3 or mod 5, c == 0 mod p is rejected too: such a p cannot divide a
# Carmichael number here, since p-1 would then share a factor with 15.
sub quad_sieve_ok ($c_mpz) {
    return
         vec($TAB1, Rmpz_fdiv_ui($c_mpz, $MOD1), 1)
      && vec($TAB2, Rmpz_fdiv_ui($c_mpz, $MOD2), 1)
      && vec($TAB3, Rmpz_fdiv_ui($c_mpz, $MOD3), 1)
      && vec($TAB4, Rmpz_fdiv_ui($c_mpz, $MOD4), 1);
}

# Verify c-4, c-2, c+2, c+4 are all prime (after the combined wheel sieve).
sub check_quad_primes ($c_mpz) {
    Rmpz_sub_ui($Z_TEST, $c_mpz, 4);
    Rmpz_probab_prime_p($Z_TEST, 1) > 0 or return 0;

    Rmpz_add_ui($Z_TEST, $Z_TEST, 2);    # c - 2
    Rmpz_probab_prime_p($Z_TEST, 1) > 0 or return 0;

    Rmpz_add_ui($Z_TEST, $Z_TEST, 4);    # c + 2
    Rmpz_probab_prime_p($Z_TEST, 1) > 0 or return 0;

    Rmpz_add_ui($Z_TEST, $Z_TEST, 2);    # c + 4
    Rmpz_probab_prime_p($Z_TEST, 1) > 0 or return 0;

    # Stronger Math::Prime::Util check; with its GMP backend installed it
    # also attempts a proof for large candidates.
    Rmpz_sub_ui($Z_TEST, $c_mpz, 4);
    is_prime(z_string($Z_TEST)) or return 0;

    Rmpz_add_ui($Z_TEST, $Z_TEST, 2);
    is_prime(z_string($Z_TEST)) or return 0;

    Rmpz_add_ui($Z_TEST, $Z_TEST, 4);
    is_prime(z_string($Z_TEST)) or return 0;

    Rmpz_add_ui($Z_TEST, $Z_TEST, 2);
    is_prime(z_string($Z_TEST)) or return 0;

    return 1;
}

# ---------------------------------------------------------------------------
# Narrow-range solver: CRT wheel + bit-tables for c = 60*m + 45 in [A, B]
# ---------------------------------------------------------------------------

sub is_carmichael_mpz ($c_mpz, $req_k = undef) {
    my $c_str = z_string($c_mpz);
    my @f     = factor_exp($c_str);
    return 0 if @f < 4;
    return 0 if defined($req_k) && @f != $req_k;

    Rmpz_sub_ui($Z_CM1, $c_mpz, 1);
    state $z_pm1 = Rmpz_init();
    for my $pe (@f) {
        return 0 if $pe->[1] != 1;
        my $p = $pe->[0];
        return 0 unless is_prime($p);
        Rmpz_set_str($z_pm1, "$p", 10);
        Rmpz_sub_ui($z_pm1, $z_pm1, 1);
        return 0 if !Rmpz_divisible_p($Z_CM1, $z_pm1);
    }
    return 1;
}

sub solve_narrow_range ($A, $B, $req_k = undef, $verbose = 0) {
    my $started = time();
    init_tables();

    my ($mA, $mB) = (Rmpz_init(), Rmpz_init());
    Rmpz_sub_ui($mA, $A, 45);
    Rmpz_fdiv_q_ui($mA, $mA, 60);
    Rmpz_sub_ui($mB, $B, 45);
    Rmpz_fdiv_q_ui($mB, $mB, 60);

    return [] if Rmpz_cmp($mA, $mB) > 0;

    state $wheel_cache;
    if (!defined $wheel_cache) {
        my @w_primes = (7, 11, 13, 17, 19, 23);
        my $mod      = 1;
        my @res      = (0);

        for my $p (@w_primes) {
            my $inv60 = invmod(60 % $p, $p);
            my %bad   = map { mulmod(($p - ($_ % $p)) % $p, $inv60, $p) => 1 } (41, 43, 47, 49);
            if (($p % 3 == 1) || ($p % 5 == 1)) {
                $bad{mulmod(($p - (45 % $p)) % $p, $inv60, $p)} = 1;
            }
            my @adm  = grep { !$bad{$_} } 0 .. $p - 1;
            my $minv = invmod($mod % $p, $p);
            my @next;
            for my $a (@adm) {
                for my $r (@res) {
                    my $t = (($a - ($r % $p)) % $p) * $minv % $p;
                    push @next, $r + $mod * $t;
                }
            }
            @res = sort { $a <=> $b } @next;
            $mod *= $p;
        }

        my @t_primes = (29, 31, 37, 41, 43);
        my $t_mod    = 1;
        my $combined;
        for my $p (@t_primes) {
            my $inv60 = invmod(60 % $p, $p);
            my %bad   = map { mulmod(($p - ($_ % $p)) % $p, $inv60, $p) => 1 } (41, 43, 47, 49);
            if (($p % 3 == 1) || ($p % 5 == 1)) {
                $bad{mulmod(($p - (45 % $p)) % $p, $inv60, $p)} = 1;
            }
            my @adm = grep { !$bad{$_} } 0 .. $p - 1;
            my $pat = "\0" x $p;
            substr($pat, $_, 1, "\1") for @adm;
            my $tiled = $pat x $t_mod;
            $combined = defined($combined) ? ($combined &. $tiled) : $tiled;
            $t_mod *= $p;
        }

        $wheel_cache = {
                        mod   => $mod,
                        res   => \@res,
                        t_mod => $t_mod,
                        t_tab => pack('b*', $combined),
                       };
    }

    my ($W, $res_ref, $TM, $TTAB) = @{$wheel_cache}{qw(mod res t_mod t_tab)};
    my @results;

    my ($base, $rem, $m_cur, $c_cur, $t_step) = map { Rmpz_init() } 1 .. 5;
    Rmpz_fdiv_qr_ui($base, $rem, $mA, $W);
    Rmpz_mul_ui($base, $base, $W);

    my $q_base  = Rmpz_fdiv_ui($base, $TM);
    my $w_mod_t = $W % $TM;
    my $n_res   = scalar(@$res_ref);

    while (Rmpz_cmp($base, $mB) <= 0) {
        my $lo_idx = 0;
        if (Rmpz_cmp($base, $mA) < 0) {
            Rmpz_sub($t_step, $mA, $base);
            my $target = Rmpz_get_ui($t_step);
            my ($lo, $hi) = (0, $n_res);
            while ($lo < $hi) {
                my $mid = ($lo + $hi) >> 1;
                $res_ref->[$mid] < $target ? ($lo = $mid + 1) : ($hi = $mid);
            }
            $lo_idx = $lo;
        }

        my $hi_idx = $n_res;
        Rmpz_sub($t_step, $mB, $base);
        if (Rmpz_cmp_ui($t_step, $W) < 0) {
            my $target = Rmpz_get_ui($t_step);
            my ($lo, $hi) = ($lo_idx, $n_res);
            while ($lo < $hi) {
                my $mid = ($lo + $hi) >> 1;
                $res_ref->[$mid] <= $target ? ($lo = $mid + 1) : ($hi = $mid);
            }
            $hi_idx = $lo;
        }

        for (my $i = $lo_idx ; $i < $hi_idx ; ++$i) {
            my $r = $res_ref->[$i];
            next unless vec($TTAB, ($q_base + $r) % $TM, 1);

            Rmpz_add_ui($m_cur, $base, $r);
            Rmpz_mul_ui($c_cur, $m_cur, 60);
            Rmpz_add_ui($c_cur, $c_cur, 45);

            if (   vec($TAB3, Rmpz_fdiv_ui($c_cur, $MOD3), 1)
                && vec($TAB4, Rmpz_fdiv_ui($c_cur, $MOD4), 1)
                && check_quad_primes($c_cur)
                && is_carmichael_mpz($c_cur, $req_k)) {
                push @results, Rmpz_init_set($c_cur);
            }
        }

        Rmpz_add_ui($base, $base, $W);
        $q_base = ($q_base + $w_mod_t) % $TM;
    }

    if ($verbose) {
        printf STDERR "narrow-sieve: results=%d, time=%.3f s\n", scalar(@results), time() - $started;
    }

    return \@results;
}

# ---------------------------------------------------------------------------
# Constructive Korselt DFS for k >= 4
# ---------------------------------------------------------------------------

sub find_carmichael_prime_quads ($A_input, $B_input, %opt) {
    my $started = time();

    my $force_bits  = parse_nonnegative_native('--force-bits',  $opt{force_bits}  // 80);
    my $force_count = parse_nonnegative_native('--force-count', $opt{force_count} // 16);
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $step_div    = parse_nonnegative_native('--step-div', $opt{step_div} // 64);
    my $req_k       = defined($opt{k}) ? parse_nonnegative_native('--k', $opt{k}) : undef;
    my $verbose     = $opt{verbose} // 0;

    die "--force-ratio must be a non-negative number\n"
      if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;
    return [] if defined($req_k) && $req_k < 4;

    my $A = parse_big_int($A_input);
    my $B = parse_big_int($B_input);

    return [] if Rmpz_cmp($A, $B) > 0;

    # Clamp A >= 5865 and align A, B to c == 45 (mod 60)
    if (Rmpz_cmp_ui($A, MIN_CANDIDATE) < 0) {
        Rmpz_set_ui($A, MIN_CANDIDATE);
    }
    my $remA = Rmpz_fdiv_ui($A, 60);
    if ($remA != 45) {
        Rmpz_add_ui($A, $A, (45 - $remA) % 60);
    }
    my $remB = Rmpz_fdiv_ui($B, 60);
    if ($remB != 45) {
        Rmpz_sub_ui($B, $B, ($remB - 45) % 60);
    }
    return [] if Rmpz_cmp($A, $B) > 0;

    # Use CRT wheel sieve directly when interval width <= NARROW_SPAN
    my $span = Rmpz_init();
    Rmpz_sub($span, $B, $A);
    if (Rmpz_cmp_ui($span, NARROW_SPAN) <= 0) {
        return solve_narrow_range($A, $B, $req_k, $verbose);
    }

    init_tables();

    # Build prefix products of smallest valid primes: p1=3, p2=5, p3=17, p4=23, ...
    my @prefix = (Rmpz_init_set_ui(1), Rmpz_init_set_ui(3), Rmpz_init_set_ui(15),);
    my $cand_p = 13;
    while (1) {
        $cand_p = next_valid_prime($cand_p);
        my $z = Rmpz_init();
        z_mul_uv($z, $prefix[-1], $cand_p);
        last if Rmpz_cmp($z, $B) > 0;
        push @prefix, $z;
        last if defined($req_k) && $#prefix >= $req_k;
    }

    my $k_min = $req_k // 4;
    my $k_max = defined($req_k) ? ($#prefix >= $req_k ? $req_k : 0) : $#prefix;
    return [] if $k_max < $k_min;

    # Sieve valid primes up to min(SIEVE_CAP, max_{k>=5} (B / prefix[2])^(1/(k-2)))
    my $sieve_limit = Rmpz_init_set_ui(61);
    if ($k_max >= 5) {
        my $tmp = Rmpz_init();
        for my $k (($k_min < 5 ? 5 : $k_min) .. $k_max) {
            for my $d (2 .. $k - 2) {
                Rmpz_fdiv_q($tmp, $B, $prefix[$d]);
                Rmpz_root($tmp, $tmp, $k - $d);
                Rmpz_set($sieve_limit, $tmp) if Rmpz_cmp($tmp, $sieve_limit) > 0;
            }
        }
    }

    my $sieve_max =
      Rmpz_cmp_ui($sieve_limit, SIEVE_CAP) > 0
      ? SIEVE_CAP
      : Rmpz_get_ui($sieve_limit);

    # Filtered prime array @P: all primes p in [17, $sieve_max] with p == 2 (mod 3) and p != 1 (mod 5).
    my @P;
    forprimes {
        push @P, $_ if ($_ % 3 == 2) && ($_ % 5 != 1);
    }
    17, $sieve_max;

    my @results;
    my $NULL     = $Math::GMPz::NULL;
    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    my ($visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $carmichael_hits) = (0) x 6;

    # Shared scratch GMP integers
    my ($F, $T, $T2, $T3, $Q, $N1, $N, $L3) = map { Rmpz_init() } 1 .. 8;
    my ($L2, $M2, $H, $LO, $M2M1, $TT, $NN) = map { Rmpz_init() } 1 .. 7;

    for my $k ($k_min .. $k_max) {
        my @M  = map { Rmpz_init() } 0 .. $k;
        my @LL = map { Rmpz_init() } 0 .. $k;
        my @QM = map { Rmpz_init() } 0 .. $k;
        my @QN = map { Rmpz_init() } 0 .. $k;
        my @AQ = map { Rmpz_init() } 0 .. $k;

        # Root at depth d = 2: p_1 = 3, p_2 = 5 => m = 15, L = lcm(2, 4) = 4
        Rmpz_set_ui($M[2],  15);
        Rmpz_set_ui($LL[2], 4);

        my $dfs;
        $dfs = sub ($d, $i0, $lo_prime, $rem) {
            ++$visited_nodes;

            my $m    = $M[$d];
            my $L    = $LL[$d];
            my $qmax = $QM[$d];
            my $qmin = $QN[$d];
            my $aq   = $AQ[$d];

            Rmpz_fdiv_q($qmax, $B, $m);

            # Upper bound on next prime: p^rem <= qmax
            Rmpz_root($T, $qmax, $rem);
            my $hi_fits = Rmpz_fits_ulong_p($T);
            my $hi;
            if ($hi_fits) {
                $hi = Rmpz_get_ui($T);
            }
            elsif (   $rem == 2
                   && Rmpz_fits_ulong_p($m)
                   && Rmpz_get_ui($m) <= D_METHOD_LIMIT) {

                # In the divisor tail method p-1 divides (m-1)(m+d),
                # with d < m, hence p <= 2*m^2.  This is a safe upper bound
                # even when sqrt(B/m) itself does not fit in an unsigned long.
                my $mn = Rmpz_get_ui($m);
                $hi = 2 * $mn * $mn + 1;
            }
            else {
                die "Search bound for a remaining prime factor exceeds the native unsigned-long range; "
                  . "split the interval or use a platform with a wider unsigned long.\n";
            }
            return if $lo_prime > $hi;

            # Lower bound on cofactor: product of next $rem valid primes >= lo_prime
            z_set_uv($qmin, $lo_prime);
            if ($i0 + $rem - 1 < @P) {
                z_mul_uv($qmin, $qmin, $P[$i0 + $_]) for 1 .. $rem - 1;
            }
            else {
                my $nxt = $lo_prime;
                for (1 .. $rem - 1) {
                    $nxt = next_valid_prime($nxt);
                    z_mul_uv($qmin, $qmin, $nxt);
                }
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            Rmpz_cdiv_q($aq, $A, $m);
            if (Rmpz_cmp($aq, $qmin) > 0) {
                Rmpz_set($qmin, $aq);
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }

            # ---- Forced completion with mod-3 lifting ----------------------
            if ($force_ok && Rmpz_cmp_ui($L, 4) > 0) {
                Rmpz_invert($F, $m, $L) or die "Internal error: modular inverse failed\n";

                my $target_mod3 = ($rem & 1) ? 2 : 1;
                my $f_mod3      = Rmpz_fdiv_ui($F, 3);
                if ($f_mod3 != $target_mod3) {
                    my $l_mod3 = Rmpz_fdiv_ui($L, 3);
                    my $step   = ((($target_mod3 - $f_mod3) % 3) * $l_mod3) % 3;
                    Rmpz_addmul_ui($F, $L, $step);
                }
                Rmpz_mul_ui($L3, $L, 3);

                if (Rmpz_cmp($F, $qmin) < 0) {
                    Rmpz_sub($T, $qmin, $F);
                    Rmpz_cdiv_q($T, $T, $L3);
                    Rmpz_addmul($F, $T, $L3);
                }
                return if Rmpz_cmp($F, $qmax) > 0;

                Rmpz_sub($T, $qmax, $F);
                Rmpz_fdiv_q($T, $T, $L3);

                if (Rmpz_fits_ulong_p($T) && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {
                    my $cnt = Rmpz_get_ui($T) + 1;
                    my $thr = $force_count;
                    if ($force_ratio > 0) {
                        my $N_est = $hi > $lo_prime ? ($hi / log($hi) - $lo_prime / log($lo_prime > 2 ? $lo_prime : 3)) : 1;
                        $N_est = 1 if $N_est < 1;
                        my $by_cost = $force_ratio * $N_est;
                        $thr = $by_cost if $by_cost > $thr;
                    }

                    if ($cnt <= $thr) {
                        ++$forced_nodes;
                        Rmpz_set($Q, $F);

                        while (Rmpz_cmp($Q, $qmax) <= 0) {
                            Rmpz_mul($N, $m, $Q);

                            if (quad_sieve_ok($N)) {
                                ++$factorizations;
                                my $qs = Rmpz_fits_ulong_p($Q) ? Rmpz_get_ui($Q) : z_string($Q);

                                if (is_rough($qs, $lo_prime) && is_almost_prime($rem, $qs)) {
                                    my @f = factor_exp($qs);
                                    if (@f == $rem) {
                                        my $ok           = 1;
                                        my $first_factor = $f[0][0];
                                        Rmpz_set_str($T3, "$first_factor", 10);
                                        $ok = 0 if Rmpz_cmp_ui($T3, $lo_prime) < 0;
                                        Rmpz_sub_ui($N1, $N, 1);
                                        for my $pe (@f) {
                                            my ($s, $e) = @$pe;
                                            if ($e != 1 || !is_prime($s)) {
                                                $ok = 0;
                                                last;
                                            }
                                            Rmpz_set_str($T3, "$s", 10);
                                            if (Rmpz_fdiv_ui($T3, 3) != 2 || Rmpz_fdiv_ui($T3, 5) == 1) {
                                                $ok = 0;
                                                last;
                                            }
                                            Rmpz_sub_ui($T3, $T3, 1);
                                            if (!Rmpz_divisible_p($N1, $T3)) {
                                                $ok = 0;
                                                last;
                                            }
                                        }
                                        if ($ok) {
                                            ++$carmichael_hits;
                                            if (check_quad_primes($N)) {
                                                push @results, Rmpz_init_set($N);
                                            }
                                        }
                                    }
                                }
                            }
                            Rmpz_add($Q, $Q, $L3);
                        }
                        return;
                    }
                }
            }

            # ---- Ordinary recursion (rem > 2) ------------------------------
            if ($rem > 2) {
                my $child_m   = $M[$d + 1];
                my $child_lcm = $LL[$d + 1];

                my $i = $i0;
                while ($i < @P) {
                    my $p = $P[$i];
                    last if $p > $hi;
                    ++$i;
                    my $pm1 = $p - 1;

                    next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;
                    Rmpz_lcm_ui($child_lcm, $L, $pm1);
                    next if Rmpz_cmp($child_lcm, $B) >= 0;

                    Rmpz_mul_ui($child_m, $m, $p);
                    my $next_lo = $i < @P ? $P[$i] : next_valid_prime($p);
                    $dfs->($d + 1, $i, $next_lo, $rem - 1);
                }

                if ($hi > $sieve_max) {
                    my $start = ($i0 < @P ? $sieve_max : $lo_prime - 1) + 1;
                    forprimes {
                        my $p = $_;
                        if (($p % 3 == 2) && ($p % 5 != 1)) {
                            my $pm1 = $p - 1;
                            if (Rmpz_gcd_ui($NULL, $m, $pm1) == 1) {
                                Rmpz_lcm_ui($child_lcm, $L, $pm1);
                                if (Rmpz_cmp($child_lcm, $B) < 0) {
                                    z_mul_uv($child_m, $m, $p);
                                    $dfs->($d + 1, scalar(@P), next_valid_prime($p), $rem - 1);
                                }
                            }
                        }
                    }
                    $start, $hi;
                }
                return;
            }

            # ---- Tail (rem == 2): two primes left, p and p_k ---------------
            ++$tail_nodes;

            # Fast divisor d-method when m is small:
            # q-1 | (m*p-1), so m*p-1 = d*(q-1), 1 <= d < m.
            # The residue restrictions imply d == 2,8,14 (mod 15).
            # Also p-1 | (m-1)*(m+d); the final candidate is checked directly
            # against p-1 | c-1 as well (the latter is essential when d and
            # p-1 are not coprime).
            if (Rmpz_fits_ulong_p($m) && Rmpz_get_ui($m) <= D_METHOD_LIMIT && $hi > Rmpz_get_ui($m)) {
                my $mn    = Rmpz_get_ui($m);
                my @f_mm1 = factor_exp($mn - 1);
                my $u_cap = 2 * $mn * $mn;
                $u_cap = $hi - 1 if ($hi - 1) < $u_cap;

                my %p_is_prime;
                for (my $base_d = 0 ; $base_d < $mn ; $base_d += 15) {
                    for my $off (2, 8, 14) {
                        my $d_val = $base_d + $off;
                        last if $d_val >= $mn;

                        my $divs = divisors_bounded(\@f_mm1, $mn + $d_val, $u_cap);
                        for my $u (@$divs) {
                            my $p = $u + 1;
                            next if $p < $lo_prime || ($p % 3 != 2) || ($p % 5 == 1);
                            if (!exists $p_is_prime{$p}) {
                                $p_is_prime{$p} = is_prime($p) ? 1 : 0;
                            }
                            next unless $p_is_prime{$p};

                            z_mul_uv($T, $m, $p);
                            Rmpz_sub_ui($T, $T, 1);
                            next if Rmpz_fdiv_ui($T, $d_val) != 0;

                            Rmpz_fdiv_q_ui($TT, $T, $d_val);
                            Rmpz_add_ui($TT, $TT, 1);
                            next if Rmpz_cmp_ui($TT, $p) <= 0;
                            next if Rmpz_fdiv_ui($TT, 3) != 2 || Rmpz_fdiv_ui($TT, 5) == 1;

                            z_mul_uv($NN, $m, $p);
                            Rmpz_mul($NN, $NN, $TT);
                            next if Rmpz_cmp($NN, $A) < 0 || Rmpz_cmp($NN, $B) > 0;

                            next unless quad_sieve_ok($NN);

                            Rmpz_sub_ui($N1, $NN, 1);
                            next unless Rmpz_divisible_p($N1, $L);
                            Rmpz_set_str($T3, "$p", 10);
                            Rmpz_sub_ui($T3, $T3, 1);
                            next unless Rmpz_divisible_p($N1, $T3);

                            my $pk_val = Rmpz_fits_ulong_p($TT) ? Rmpz_get_ui($TT) : z_string($TT);
                            next unless is_prime($pk_val);

                            ++$carmichael_hits;
                            if (check_quad_primes($NN)) {
                                push @results, Rmpz_init_set($NN);
                            }
                        }
                    }
                }
                return;
            }

            # Standard tail loop over candidate primes p in [lo_prime, hi]
            my $process_tail_p = sub ($p) {
                ++$tail_primes;
                my $pm1 = $p - 1;

                if (HAS_64BIT_GMP || $pm1 <= 0xFFFFFFFF) {
                    Rmpz_lcm_ui($L2, $L, $pm1);
                }
                else {
                    Rmpz_set_str($T, "$pm1", 10);
                    Rmpz_lcm($L2, $L, $T);
                }
                z_mul_uv($M2, $m, $p);

                Rmpz_invert($TT, $M2, $L2) or return;

                if (HAS_64BIT_GMP || $p <= 0xFFFFFFFF) {
                    Rmpz_fdiv_q_ui($H, $qmax, $p);
                }
                else {
                    Rmpz_set_str($T, "$p", 10);
                    Rmpz_fdiv_q($H, $qmax, $T);
                }
                return if Rmpz_cmp($TT, $H) > 0;

                # Lift residue TT (mod L2) to TT == 2 (mod 3) modulo 3*L2
                my $t_mod3 = Rmpz_fdiv_ui($TT, 3);
                if ($t_mod3 != 2) {
                    my $l2_mod3 = Rmpz_fdiv_ui($L2, 3);
                    my $step    = (((2 - $t_mod3) % 3) * $l2_mod3) % 3;
                    Rmpz_addmul_ui($TT, $L2, $step);
                    return if Rmpz_cmp($TT, $H) > 0;
                }
                Rmpz_mul_ui($L2, $L2, 3);

                Rmpz_sub_ui($M2M1, $M2, 1);

                # Single candidate in window
                Rmpz_add($T2, $TT, $L2);
                if (Rmpz_cmp($T2, $H) > 0) {
                    z_set_uv($T2, $p + 1);
                    return if Rmpz_cmp($TT, $T2) <= 0;
                    return if Rmpz_fdiv_ui($TT, 5) == 1;
                    Rmpz_sub_ui($T2, $TT, 1);
                    return if !Rmpz_divisible_p($M2M1, $T2);

                    Rmpz_mul($NN, $M2, $TT);
                    return if Rmpz_cmp($NN, $A) < 0;
                    return unless quad_sieve_ok($NN);

                    my $pk_val = Rmpz_fits_ulong_p($TT) ? Rmpz_get_ui($TT) : z_string($TT);
                    if (is_prime($pk_val)) {
                        ++$carmichael_hits;
                        if (check_quad_primes($NN)) {
                            push @results, Rmpz_init_set($NN);
                        }
                    }
                    return;
                }

                # Multiple candidates: (p_k - 1) | (M2 - 1) => p_k <= (M2 + 1) / 2
                Rmpz_add_ui($T2, $M2, 1);
                Rmpz_fdiv_q_2exp($T2, $T2, 1);
                Rmpz_set($H, $T2) if Rmpz_cmp($T2, $H) < 0;

                z_set_uv($LO, $p + 2);
                if (HAS_64BIT_GMP || $p <= 0xFFFFFFFF) {
                    Rmpz_cdiv_q_ui($T2, $aq, $p);
                }
                else {
                    Rmpz_set_str($T, "$p", 10);
                    Rmpz_cdiv_q($T2, $aq, $T);
                }
                Rmpz_set($LO, $T2) if Rmpz_cmp($T2, $LO) > 0;

                if (Rmpz_cmp($TT, $LO) < 0) {
                    Rmpz_sub($T2, $LO, $TT);
                    Rmpz_cdiv_q($T2, $T2, $L2);
                    Rmpz_addmul($TT, $T2, $L2);
                }
                return if Rmpz_cmp($TT, $H) > 0;

                Rmpz_sub($T2, $H, $TT);
                Rmpz_fdiv_q($T2, $T2, $L2);

                my $native = Rmpz_fits_ulong_p($M2M1) && Rmpz_fits_ulong_p($H) && Rmpz_fits_ulong_p($L2);

                if ($native && $step_div > 0 && Rmpz_fits_ulong_p($T2) && Rmpz_get_ui($T2) >= $step_div) {
                    my $Hn = Rmpz_get_ui($H);
                    my $Tn = Rmpz_get_ui($TT);
                    my $Ln = Rmpz_get_ui($L2);

                    for my $dv (divisors(Rmpz_get_ui($M2M1), $Hn - 1)) {
                        my $pk = $dv + 1;
                        next if $pk < $Tn;
                        last if $pk > $Hn;
                        next if ($pk - $Tn) % $Ln != 0 || ($pk % 5 == 1);

                        Rmpz_mul_ui($NN, $M2, $pk);
                        next unless quad_sieve_ok($NN);

                        if (is_prime($pk)) {
                            ++$carmichael_hits;
                            if (check_quad_primes($NN)) {
                                push @results, Rmpz_init_set($NN);
                            }
                        }
                    }
                    return;
                }

                if ($native) {
                    my ($tn, $hn, $ln, $mn) = (Rmpz_get_ui($TT), Rmpz_get_ui($H), Rmpz_get_ui($L2), Rmpz_get_ui($M2M1),);
                    for (; $tn <= $hn ; $tn += $ln) {
                        next if ($tn % 5 == 1) || ($mn % ($tn - 1) != 0);
                        Rmpz_mul_ui($NN, $M2, $tn);
                        next unless quad_sieve_ok($NN);

                        if (is_prime($tn)) {
                            ++$carmichael_hits;
                            if (check_quad_primes($NN)) {
                                push @results, Rmpz_init_set($NN);
                            }
                        }
                    }
                    return;
                }

                while (Rmpz_cmp($TT, $H) <= 0) {
                    if (Rmpz_fdiv_ui($TT, 5) != 1) {
                        Rmpz_sub_ui($T2, $TT, 1);
                        if (Rmpz_divisible_p($M2M1, $T2)) {
                            Rmpz_mul($NN, $M2, $TT);
                            if (quad_sieve_ok($NN)) {
                                my $pk_val = Rmpz_fits_ulong_p($TT) ? Rmpz_get_ui($TT) : z_string($TT);
                                if (is_prime($pk_val)) {
                                    ++$carmichael_hits;
                                    if (check_quad_primes($NN)) {
                                        push @results, Rmpz_init_set($NN);
                                    }
                                }
                            }
                        }
                    }
                    Rmpz_add($TT, $TT, $L2);
                }
            };

            my $i = $i0;
            while ($i < @P && $P[$i] <= $hi) {
                $process_tail_p->($P[$i]);
                ++$i;
            }

            if ($hi > $sieve_max) {
                my $start = ($i0 < @P ? $sieve_max : $lo_prime - 1) + 1;
                forprimes {
                    $process_tail_p->($_) if ($_ % 3 == 2) && ($_ % 5 != 1);
                }
                $start, $hi;
            }
        };

        $dfs->(2, 0, $P[0], $k - 2);
    }

    @results = sort { Rmpz_cmp($a, $b) } @results;

    if ($verbose) {
        printf STDERR "k=%d..%d, sieve=%d, nodes=%d, tails=%d, tail_primes=%d, forced=%d, factorizations=%d, carmichael_hits=%d, results=%d, time=%.3f s\n",
          $k_min, $k_max, $sieve_max, $visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $carmichael_hits, scalar(@results),
          time() - $started;
    }

    return \@results;
}

# ---------------------------------------------------------------------------
# Command-line interface & verification examples
# ---------------------------------------------------------------------------

sub usage () {
    print <<'USAGE';
Usage:
  perl prime_carm_fast.pl [options] A B [k]

Find all Carmichael numbers c in the inclusive interval [A, B] such that
c-4, c-2, c+2, and c+4 are all prime.  The search uses Korselt's criterion,
CRT residue wheels, and a constructive search over the distinct prime factors.
Optionally restrict to exactly k distinct prime factors (k >= 4).

Options:
  --k=N             Restrict search to k distinct prime factors (k >= 4)
  --force-bits=N    Maximum bit length for forced cofactor factoring (default: 80)
  --force-count=N   Always factor directly when <= N candidates remain (default: 16)
  --force-ratio=X   Factor directly when candidates <= X * loop estimate (default: 0.75)
  --step-div=N      Use divisors(m-1) when terminal progression >= N steps (default: 64)
  --verbose         Print search statistics to STDERR
  --help            Show this help

With no positional arguments, run verification checks on known terms.
USAGE
}

my $k_opt;
my $force_bits  = 80;
my $force_count = 16;
my $force_ratio = 0.75;
my $step_div    = 64;
my $verbose     = 0;
my $help        = 0;

GetOptions(
           'k=s'           => \$k_opt,
           'force-bits=s'  => \$force_bits,
           'force-count=s' => \$force_count,
           'force-ratio=s' => \$force_ratio,
           'step-div=s'    => \$step_div,
           'verbose!'      => \$verbose,
           'help|h'        => \$help,
          )
  or die "Try --help for usage.\n";

if ($help) {
    usage();
    exit 0;
}

if (!@ARGV) {
    my @known = qw(
      2162047771099460687745
      5907293897507586869186248712967265665
      16030898110905504682398158954397323265
      194283294739242674882232293606657572545
      390585702088805803805883310564419251745
      438951379105828901832409284979904063745
      6128381514199960044103804583091256001985
      22641955615218380340306968199690143537985
      23964315547457326471147890094777878767745
      40717010217457082342313879433358234054145
      74304924978979692503805526321353400004865
    );

    for my $c (@known) {
        my $lo = parse_big_int($c);
        my $hi = Rmpz_init_set($lo);
        Rmpz_sub_ui($lo, $lo, 100);
        Rmpz_add_ui($hi, $hi, 100);

        my $res = find_carmichael_prime_quads(z_string($lo), z_string($hi), verbose => 1);
        my @got = map { z_string($_) } @$res;
        die "Self-test failed for $c (found: @got)\n"
          unless grep { $_ eq $c } @got;
        say "Verified: $c";
    }
}
else {
    die "Expected two or three positional arguments: A B [k]\n" if @ARGV < 2 || @ARGV > 3;
    my ($A, $B, $k_pos) = @ARGV;
    my $k = $k_pos // $k_opt;
    my $res = find_carmichael_prime_quads(
                                          $A, $B,
                                          k           => $k,
                                          force_bits  => $force_bits,
                                          force_count => $force_count,
                                          force_ratio => $force_ratio,
                                          step_div    => $step_div,
                                          verbose     => $verbose,
                                         );
    say z_string($_) for @$res;
}
