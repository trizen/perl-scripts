#!/usr/bin/env perl

use v5.36;
use strict;
use warnings;

use IO::Handle;
use List::Util  qw(shuffle);
use Time::HiRes qw(time);

use Math::GMPz        qw(:mpz);
use Math::Prime::Util qw(
  primes factor_exp is_prime znprimroot mulmod
  is_strong_pseudoprime is_strong_lucas_pseudoprime
);
use Math::Prime::Util::GMP;

STDOUT->autoflush(1);
STDERR->autoflush(1);

# Upper bound on prime-power coordinate modulus q^e (< 2^19, safe for 32-bit IVs)
use constant MAX_QE => 500_000;

# ---------------------------------------------------------------------------
# GMP and Fibonacci-Lucas helpers (32-bit and 64-bit safe)
# ---------------------------------------------------------------------------

sub z_str ($z) {
    return Rmpz_get_str($z, 10);
}

sub mpz_is_prime ($z) {
    return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
}

sub greatest_prime_factor ($n) {
    my @f = factor_exp($n);
    return @f ? $f[-1][0] : 1;
}

sub gcd_int ($a, $b) {
    while ($b != 0) {
        ($a, $b) = ($b, $a % $b);
    }
    return $a;
}

# Check whether odd prime $p divides Fibonacci number F_m = U_m(1, -1)
# Uses binary doubling with Q_k = (-1)^k in {+1, -1} (no modular inversions)
sub lucas_F_divides ($m, $p) {
    return 1 if Rmpz_cmp_ui($m, 0) == 0;

    my $bits  = Rmpz_sizeinbase($m, 2);
    my $U     = Rmpz_init_set_ui(1);
    my $V     = Rmpz_init_set_ui(1);
    my $t1    = Rmpz_init();
    my $t2    = Rmpz_init();
    my $q_neg = 1;                        # 1 if Q_k == -1, 0 if Q_k == +1

    for (my $bit = $bits - 2 ; $bit >= 0 ; --$bit) {

        # Double: k -> 2k
        # U_{2k} = U_k * V_k mod p
        Rmpz_mul($U, $U, $V);
        Rmpz_mod($U, $U, $p);

        # V_{2k} = V_k^2 - 2*Q_k mod p
        Rmpz_mul($V, $V, $V);
        if ($q_neg) {
            Rmpz_add_ui($V, $V, 2);
        }
        else {
            Rmpz_sub_ui($V, $V, 2);
        }
        Rmpz_mod($V, $V, $p);
        $q_neg = 0;    # Q_{2k} = +1

        # Step: 2k -> 2k + 1 if bit is set
        if (Rmpz_tstbit($m, $bit)) {

            # U_{2k+1} = (U_{2k} + V_{2k}) / 2 mod p
            Rmpz_add($t1, $U,  $V);
            Rmpz_add($t1, $t1, $p) if Rmpz_odd_p($t1);
            Rmpz_tdiv_q_2exp($t1, $t1, 1);
            Rmpz_mod($t1, $t1, $p);

            # V_{2k+1} = (5*U_{2k} + V_{2k}) / 2 mod p
            Rmpz_mul_ui($t2, $U, 5);
            Rmpz_add($t2, $t2, $V);
            Rmpz_add($t2, $t2, $p) if Rmpz_odd_p($t2);
            Rmpz_tdiv_q_2exp($t2, $t2, 1);
            Rmpz_mod($t2, $t2, $p);

            Rmpz_set($U, $t1);
            Rmpz_set($V, $t2);
            $q_neg = 1;    # Q_{2k+1} = -1
        }
    }

    return Rmpz_cmp_ui($U, 0) == 0 ? 1 : 0;
}

# Compute exact multiplicative order of 2 mod p and its prime factorization
sub mpz_ord2 ($p, $pm1_fac_ref) {
    my $ord = Rmpz_init();
    Rmpz_sub_ui($ord, $p, 1);

    my $two  = Rmpz_init_set_ui(2);
    my $cand = Rmpz_init();
    my $res  = Rmpz_init();
    my @fac;

    for my $pe (@$pm1_fac_ref) {
        my ($q, $e) = @$pe;
        my $cur_e = $e;
        while ($cur_e > 0) {
            Rmpz_divexact_ui($cand, $ord, $q);
            Rmpz_powm($res, $two, $cand, $p);
            last if Rmpz_cmp_ui($res, 1) != 0;
            Rmpz_set($ord, $cand);
            --$cur_e;
        }
        push @fac, [$q, $cur_e] if $cur_e > 0;
    }

    return ($ord, \@fac);
}

# Compute exact Fibonacci rank of apparition omega_5(p) and its prime factorization
sub mpz_omega5 ($p, $bound_z, $bound_fac_ref) {
    my $omega = Rmpz_init_set($bound_z);
    my $cand  = Rmpz_init();
    my @fac;

    for my $pe (@$bound_fac_ref) {
        my ($q, $e) = @$pe;
        my $cur_e = $e;
        while ($cur_e > 0) {
            Rmpz_divexact_ui($cand, $omega, $q);
            last if !lucas_F_divides($cand, $p);
            Rmpz_set($omega, $cand);
            --$cur_e;
        }
        push @fac, [$q, $cur_e] if $cur_e > 0;
    }

    return ($omega, \@fac);
}

# ---------------------------------------------------------------------------
# Smoothness-ranked prime pool and expanding step parameters (excluding 5)
# ---------------------------------------------------------------------------

my @RANKED_PRIMES = do {
    my @ps = grep { $_ >= 7 } @{primes(7, 20_000)};
    sort { greatest_prime_factor($a - 1) <=> greatest_prime_factor($b - 1) || $a <=> $b }
      @ps;
};

# Reserve small primes q == 5 (mod 6) for M_+ (excluding 5)
my %RESERVED_PLUS = map  { $_ => 1 } (11, 17, 23, 29, 41, 47, 53, 59, 71, 83, 89, 101, 107, 113);
my @Q_MINUS_POOL  = grep { !$RESERVED_PLUS{$_} } @RANKED_PRIMES;

sub make_step_config ($step) {
    my $num_q_minus = 9 + $step;
    $num_q_minus = scalar(@Q_MINUS_POOL) if $num_q_minus > @Q_MINUS_POOL;

    my $e2 = 3 + int(($step + 1) / 3);
    $e2 = 10 if $e2 > 10;

    my $e3 = 2 + int(($step + 2) / 4);
    $e3 = 7 if $e3 > 7;

    my @q_minus = ([2, $e2], [3, $e3]);
    for my $i (0 .. $num_q_minus - 1) {
        my $q = $Q_MINUS_POOL[$i];
        my $exp =
            ($i < 2 && $step >= 3) ? 2
          : ($i < 4 && $step >= 6) ? 2
          :                          1;
        push @q_minus, [$q, $exp];
    }

    my $max_plus = 350 + 250 * $step;
    $max_plus = 12_000 if $max_plus > 12_000;

    # Max odd divisor d_+ | (M_+ / 2) used for Type II primes p = d_- * d_+ + 1
    my $max_d_plus = 400 + 400 * $step;
    $max_d_plus = 15_000 if $max_d_plus > 15_000;

    my $bits = 17 + int($step / 4);
    $bits = 19 if $bits > 19;
    my $sub_limit = 1 << $bits;

    my $left_limit = 200_000 + 60_000 * $step;
    $left_limit = 800_000 if $left_limit > 800_000;

    my $shuffles = 6 + int($step / 2);
    $shuffles = 18 if $shuffles > 18;

    return {
            step       => $step,
            q_minus    => \@q_minus,
            max_plus   => $max_plus,
            max_d_plus => $max_d_plus,
            sub_bits   => $bits,
            sub_limit  => $sub_limit,
            left_limit => $left_limit,
            shuffles   => $shuffles,
           };
}

# ---------------------------------------------------------------------------
# Build disjoint smooth moduli M_minus and M_plus with gcd(M_minus, M_plus) = 2
# ---------------------------------------------------------------------------

sub build_moduli ($q_minus_spec, $max_prime_plus, $step) {
    my %in_minus = map { $_->[0] => 1 } @$q_minus_spec;

    my $M_minus = Rmpz_init_set_ui(1);
    my $qe      = Rmpz_init();
    for my $pe (@$q_minus_spec) {
        my ($q, $e) = @$pe;
        Rmpz_ui_pow_ui($qe, $q, $e);
        Rmpz_mul($M_minus, $M_minus, $qe);
    }

    my $M_plus    = Rmpz_init_set_ui(2);
    my @plus_spec = ([2, 1]);
    my $hi_p3     = 11 + 2 * $step;
    my $hi_p2     = 79 + 15 * $step;

    for my $q (@{primes(7, $max_prime_plus)}) {
        next if $in_minus{$q};
        my $exp = ($q <= $hi_p3) ? 3 : ($q <= $hi_p2) ? 2 : 1;
        Rmpz_ui_pow_ui($qe, $q, $exp);
        Rmpz_mul($M_plus, $M_plus, $qe);
        push @plus_spec, [$q, $exp];
    }

    # Product of small primes <= 2000 coprime to M_minus * M_plus (excluding 5)
    my %in_either          = (%in_minus, map { $_->[0] => 1 } @plus_spec);
    my $small_coprime_prod = Rmpz_init_set_ui(1);
    for my $r (@{primes(7, 2000)}) {
        next if $in_either{$r};
        Rmpz_mul_ui($small_coprime_prod, $small_coprime_prod, $r);
    }

    return ($M_minus, $M_plus, \@plus_spec, $small_coprime_prod);
}

# Factor (p + 1) using only the known prime factors of M_plus (32-bit safe)
sub factor_pp1 ($p, $plus_spec_ref) {
    my $rem = Rmpz_init();
    Rmpz_add_ui($rem, $p, 1);

    my @fac;
    for my $pe (@$plus_spec_ref) {
        my $q = $pe->[0];
        if (Rmpz_divisible_ui_p($rem, $q)) {
            my $e = 0;
            do {
                Rmpz_tdiv_q_ui($rem, $rem, $q);
                ++$e;
            } while (Rmpz_divisible_ui_p($rem, $q));
            push @fac, [$q, $e];
            last if Rmpz_cmp_ui($rem, 1) == 0;
        }
    }
    return \@fac;
}

# Enumerate odd divisors d_+ > 1 of (M_+ / 2) up to $max_d_plus with factorizations
sub build_small_d_plus_list ($plus_spec_ref, $max_d_plus) {
    my @odd_spec = grep { $_->[0] > 2 } @$plus_spec_ref;
    my @list     = ([1, []]);

    for my $pe (@odd_spec) {
        my ($q, $max_e) = @$pe;
        last if $q > $max_d_plus;
        my $cur_len = scalar(@list);
        for my $i (0 .. $cur_len - 1) {
            my ($base_d, $base_fac) = @{$list[$i]};
            my $d = $base_d;
            for my $e (1 .. $max_e) {
                $d *= $q;
                last if $d > $max_d_plus;
                push @list, [$d, [@$base_fac, [$q, $e]]];
            }
        }
    }

    shift @list;    # remove d_+ = 1
    @list = sort { $a->[0] <=> $b->[0] } @list;
    return \@list;
}

# ---------------------------------------------------------------------------
# Generate Type I ((5/p) = -1) and Type II ((5/p) = +1) candidate primes
# ---------------------------------------------------------------------------

sub expand_bpsw_primes ($q_minus_spec, $M_minus, $M_plus, $plus_spec_ref, $small_coprime_prod, $max_d_plus, $seen_ref, $pool_ref) {
    my $d_plus_list = build_small_d_plus_list($plus_spec_ref, $max_d_plus);

    # Sort prime powers ascending so small primes prune d_- == -2 (mod q) near root
    my @sorted_spec = sort { $a->[0] <=> $b->[0] } @$q_minus_spec;

    my (@primes_q, @powers, @exps);
    my $total_divs = 1;

    for my $pe (@sorted_spec) {
        my ($q, $e) = @$pe;
        my $min_e = ($q == 2) ? 1 : 0;    # require 2 | d_-
        my (@pw_list, @ex_list);

        my $cur = Rmpz_init();
        Rmpz_ui_pow_ui($cur, $q, $min_e);
        for my $k ($min_e .. $e) {
            push @pw_list, Rmpz_init_set($cur);
            push @ex_list, $k;
            Rmpz_mul_ui($cur, $cur, $q) if $k < $e;
        }
        $total_divs *= scalar(@pw_list);
        push @primes_q, $q;
        push @powers,   \@pw_list;
        push @exps,     \@ex_list;
    }

    my $n       = scalar(@primes_q);
    my @d_stack = map { Rmpz_init() } 0 .. $n;
    Rmpz_set_ui($d_stack[0], 1);

    my $p         = Rmpz_init();
    my $pp1       = Rmpz_init();
    my $g_tmp     = Rmpz_init();
    my $res_tmp   = Rmpz_init();
    my $two_z     = Rmpz_init_set_ui(2);
    my $two_dp_z  = Rmpz_init();
    my $new_type1 = 0;
    my $new_type2 = 0;
    my @cur_fac;

    my $record_prime = sub ($p_z, $pm1_fac_ref, $bound_z, $bound_fac_ref, $c5) {
        my $ps = z_str($p_z);
        return if exists $seen_ref->{$ps};

        my ($ord2_z,   $ord2_fac)   = mpz_ord2($p_z, $pm1_fac_ref);
        my ($omega5_z, $omega5_fac) = mpz_omega5($p_z, $bound_z, $bound_fac_ref);

        my $v2 = Rmpz_scan1($ord2_z,   0);
        my $w2 = Rmpz_scan1($omega5_z, 0);

        $seen_ref->{$ps} = 1;
        push @$pool_ref,
          {
            p          => Rmpz_init_set($p_z),
            ord2_fac   => $ord2_fac,
            omega5_fac => $omega5_fac,
            v2         => $v2,
            w2         => $w2,
            c5         => $c5,
          };

        if ($c5 == 1) {
            ++$new_type1;
        }
        else {
            ++$new_type2;
        }
    };

    my $dfs = sub ($idx) {
        my $d_minus = $d_stack[$idx];

        if ($idx == $n) {

            # 1) Type I candidate: p = d_minus + 1 with (5/p) = -1 and (p + 1) | M_+
            Rmpz_add_ui($p, $d_minus, 1);
            my $r5 = Rmpz_fdiv_ui($p, 5);
            if ($r5 == 2 || $r5 == 3) {
                Rmpz_add_ui($pp1, $d_minus, 2);
                if (   Rmpz_divisible_p($M_plus, $pp1)
                    && !Rmpz_divisible_p($M_minus, $p)
                    && !Rmpz_divisible_p($M_plus,  $p)
                    && !exists $seen_ref->{z_str($p)}) {
                    my $ok = 1;
                    if (Rmpz_cmp_ui($p, 2000) > 0) {
                        Rmpz_gcd($g_tmp, $p, $small_coprime_prod);
                        $ok = 0 if Rmpz_cmp_ui($g_tmp, 1) != 0;
                    }
                    if ($ok && mpz_is_prime($p)) {
                        my @pm1_copy = map { [$_->[0], $_->[1]] } @cur_fac;
                        my $pp1_fac  = factor_pp1($p, $plus_spec_ref);
                        $record_prime->($p, \@pm1_copy, $pp1, $pp1_fac, 1);
                    }
                }
            }

            # 2) Type II candidates: p = d_minus * d_plus + 1 with (5/p) = +1,
            #    2^{d_minus} == 1 (mod p), and p | F_{2 * d_plus}
            for my $dp_entry (@$d_plus_list) {
                my ($dp, $dp_fac) = @$dp_entry;
                Rmpz_mul_ui($p, $d_minus, $dp);
                Rmpz_add_ui($p, $p, 1);

                my $r5_ii = Rmpz_fdiv_ui($p, 5);
                next if $r5_ii != 1 && $r5_ii != 4;
                next if Rmpz_divisible_p($M_minus, $p);
                next if Rmpz_divisible_p($M_plus,  $p);

                if (Rmpz_cmp_ui($p, 2000) > 0) {
                    Rmpz_gcd($g_tmp, $p, $small_coprime_prod);
                    next if Rmpz_cmp_ui($g_tmp, 1) != 0;
                }

                # Fast combined Fermat / power-residue filter: 2^{d_minus} == 1 (mod p)
                Rmpz_powm($res_tmp, $two_z, $d_minus, $p);
                next if Rmpz_cmp_ui($res_tmp, 1) != 0;

                next if exists $seen_ref->{z_str($p)};
                next if !mpz_is_prime($p);

                # Check omega_5(p) | (2 * d_plus)
                Rmpz_set_ui($two_dp_z, 2 * $dp);
                next if !lucas_F_divides($two_dp_z, $p);

                my @pm1_copy  = sort { $a->[0] <=> $b->[0] } ((map { [$_->[0], $_->[1]] } @cur_fac), (map { [$_->[0], $_->[1]] } @$dp_fac),);
                my @bound_fac = ([2, 1], map { [$_->[0], $_->[1]] } @$dp_fac);
                $record_prime->($p, \@pm1_copy, $two_dp_z, \@bound_fac, 0);
            }

            return;
        }

        my $q       = $primes_q[$idx];
        my $pw_list = $powers[$idx];
        my $ex_list = $exps[$idx];
        my $next_d  = $d_stack[$idx + 1];

        for my $i (0 .. $#$pw_list) {
            my $e = $ex_list->[$i];
            if ($e == 0) {
                Rmpz_set($next_d, $d_minus);
                __SUB__->($idx + 1);
            }
            else {
                Rmpz_mul($next_d, $d_minus, $pw_list->[$i]);
                push @cur_fac, [$q, $e];
                __SUB__->($idx + 1);
                pop @cur_fac;
            }
        }
        return;
    };

    $dfs->(0);

    if ($new_type1 + $new_type2 > 0) {
        @$pool_ref = sort { Rmpz_cmp($a->{p}, $b->{p}) } @$pool_ref;
    }

    return ($total_divs, $new_type1, $new_type2);
}

# ---------------------------------------------------------------------------
# Prune primes introducing rare prime-power factors in lcm(ord_2, omega_5)
# ---------------------------------------------------------------------------

sub prune_bucket ($bucket_ref, $min_occ) {
    my @active = (0 .. $#$bucket_ref);

    while (@active >= 10) {
        my %occ;
        for my $idx (@active) {
            my $item = $bucket_ref->[$idx];
            my %seen_q;
            $seen_q{$_->[0]} = 1 for @{$item->{ord2_fac}}, @{$item->{omega5_fac}};
            for my $q (keys %seen_q) {
                next if $q == 2;
                $occ{$q}++;
            }
        }

        my %bad_q = map { $_ => 1 } grep { $occ{$_} < $min_occ } keys %occ;
        last if !%bad_q;

        my @next_active;
        my $has_type1 = 0;
        for my $idx (@active) {
            my $item = $bucket_ref->[$idx];
            my $drop = 0;
            for my $pe (@{$item->{ord2_fac}}, @{$item->{omega5_fac}}) {
                if ($bad_q{$pe->[0]}) {
                    $drop = 1;
                    last;
                }
            }
            if (!$drop) {
                push @next_active, $idx;
                $has_type1 = 1 if $item->{c5} == 1;
            }
        }
        return [] if !$has_type1;
        @active = @next_active;
    }

    return [map { $bucket_ref->[$_] } @active];
}

# ---------------------------------------------------------------------------
# Build CRT target and discrete-log vectors in (Z / M_clean Z)^x x (Z / 2Z)
# ---------------------------------------------------------------------------

sub build_group_vectors ($items_ref) {
    my $has_type1 = 0;
    for my $it (@$items_ref) {
        if ($it->{c5} == 1) {
            $has_type1 = 1;
            last;
        }
    }
    return undef if !$has_type1;

    # Compute L_- = lcm(ord_p(2)) and L_+ = lcm(omega_5(p)) from factor lists
    my (%l_minus_exp, %l_plus_exp);
    for my $it (@$items_ref) {
        for my $pe (@{$it->{ord2_fac}}) {
            my ($q, $e) = @$pe;
            $l_minus_exp{$q} = $e if !defined($l_minus_exp{$q}) || $e > $l_minus_exp{$q};
        }
        for my $pe (@{$it->{omega5_fac}}) {
            my ($q, $e) = @$pe;
            $l_plus_exp{$q} = $e if !defined($l_plus_exp{$q}) || $e > $l_plus_exp{$q};
        }
    }

    my $L_minus = Rmpz_init_set_ui(1);
    my $L_plus  = Rmpz_init_set_ui(1);
    my $qe_z    = Rmpz_init();

    for my $q (keys %l_minus_exp) {
        Rmpz_ui_pow_ui($qe_z, $q, $l_minus_exp{$q});
        Rmpz_mul($L_minus, $L_minus, $qe_z);
    }
    for my $q (keys %l_plus_exp) {
        Rmpz_ui_pow_ui($qe_z, $q, $l_plus_exp{$q});
        Rmpz_mul($L_plus, $L_plus, $qe_z);
    }

    my $g = Rmpz_init();
    Rmpz_gcd($g, $L_minus, $L_plus);
    return undef if Rmpz_cmp_ui($g, 2) > 0;

    # Solve N == 1 (mod L_-) and N == -1 (mod L_+)
    my $M_clean = Rmpz_init();
    Rmpz_lcm($M_clean, $L_minus, $L_plus);

    my $target = Rmpz_init();
    if (Rmpz_cmp_ui($g, 1) == 0) {

        # gcd(L_-, L_+) == 1: N = 1 - 2 * L_- * (L_-^{-1} mod L_+) mod (L_- * L_+)
        my $inv = Rmpz_init();
        Rmpz_invert($inv, $L_minus, $L_plus) or return undef;
        Rmpz_mul_ui($inv, $inv, 2);
        Rmpz_mul($inv, $inv, $L_minus);
        Rmpz_set_ui($target, 1);
        Rmpz_sub($target, $target, $inv);
        Rmpz_mod($target, $target, $M_clean);
    }
    else {
        # gcd(L_-, L_+) == 2: L_- = 2A, L_+ = 2B, gcd(A, B) = 1
        my $A = Rmpz_init();
        my $B = Rmpz_init();
        Rmpz_fdiv_q_2exp($A, $L_minus, 1);
        Rmpz_fdiv_q_2exp($B, $L_plus,  1);

        my $u = Rmpz_init();
        Rmpz_invert($u, $A, $B) or return undef;
        Rmpz_sub($u, $B, $u);

        Rmpz_mul($target, $L_minus, $u);
        Rmpz_add_ui($target, $target, 1);
        Rmpz_mod($target, $target, $M_clean);
    }

    my %m_exp = %l_minus_exp;
    for my $q (keys %l_plus_exp) {
        $m_exp{$q} = $l_plus_exp{$q} if !defined($m_exp{$q}) || $l_plus_exp{$q} > $m_exp{$q};
    }

    my @coords;
    for my $q (sort { $a <=> $b } keys %m_exp) {
        my $e = $m_exp{$q};
        next if $q == 2 && $e <= 2;

        my $qe = 1;
        for (1 .. $e) {
            $qe *= $q;
            return undef if $qe > MAX_QE;
        }

        my $ord  = ($q == 2) ? (1 << ($e - 2)) : (($qe / $q) * ($q - 1));
        my $root = ($q == 2) ? 5               : znprimroot($qe);

        my %tbl;
        my $cur = 1;
        for my $x (0 .. $ord - 1) {
            $tbl{$cur} = $x;
            $cur = mulmod($cur, $root, $qe);
        }
        return undef if scalar(keys %tbl) != $ord;

        my $t_log = $tbl{Rmpz_fdiv_ui($target, $qe)};
        return undef if !defined $t_log;

        my @p_logs;
        my $sub_gcd = $ord;
        for my $it (@$items_ref) {
            my $xl = $tbl{Rmpz_fdiv_ui($it->{p}, $qe)};
            return undef if !defined $xl;
            push @p_logs, $xl;
            $sub_gcd = gcd_int($sub_gcd, $xl) if $sub_gcd > 1 && $xl > 0;
        }

        if ($sub_gcd > 1) {
            return undef if ($t_log % $sub_gcd) != 0;
            $ord = int($ord / $sub_gcd);
            next if $ord == 1;
            $t_log = int($t_log / $sub_gcd);
            $_     = int($_ / $sub_gcd) for @p_logs;
        }

        push @coords,
          {
            mod    => $ord,
            target => $t_log,
            logs   => \@p_logs,
          };
    }

    # Append Z/2Z coordinate enforcing Jacobi symbol (5 / N) = -1
    push @coords,
      {
        mod    => 2,
        target => 1,
        logs   => [map { $_->{c5} } @$items_ref],
      };

    @coords = sort { $a->{mod} <=> $b->{mod} } @coords;

    my $n          = scalar(@$items_ref);
    my $r          = scalar(@coords);
    my @moduli     = map { $_->{mod} } @coords;
    my @target_vec = map { $_->{target} } @coords;

    my @vecs;
    for my $i (0 .. $n - 1) {
        my @v = map { $coords[$_]{logs}[$i] } 0 .. $r - 1;
        push @vecs, \@v;
    }

    return ($M_clean, $target, \@moduli, \@target_vec, \@vecs);
}

# ---------------------------------------------------------------------------
# Gray-code subset enumeration helpers
# ---------------------------------------------------------------------------

sub decode_mask ($indices_ref, $mask) {
    my @chosen;
    my $bit = 0;
    while ($mask) {
        push @chosen, $indices_ref->[$bit] if $mask & 1;
        $mask >>= 1;
        ++$bit;
    }
    return @chosen;
}

sub walk_gray_subsets ($indices_ref, $vecs_ref, $moduli_ref, $cb) {
    my $k   = scalar(@$indices_ref);
    my $r   = scalar(@$moduli_ref);
    my @sum = (0) x $r;

    $cb->(0, \@sum);
    return if $k == 0;

    my @q_vecs = map { $vecs_ref->[$_] } @$indices_ref;
    my $total  = 1 << $k;
    my $mask   = 0;

    for my $step (1 .. $total - 1) {
        my $bit = 0;
        my $t   = $step;
        while (($t & 1) == 0) {
            $t >>= 1;
            ++$bit;
        }

        my $bit_mask = 1 << $bit;
        my $v        = $q_vecs[$bit];

        if ($mask & $bit_mask) {
            $mask ^= $bit_mask;
            for my $j (0 .. $r - 1) {
                my $s = $sum[$j] - $v->[$j];
                $s += $moduli_ref->[$j] if $s < 0;
                $sum[$j] = $s;
            }
        }
        else {
            $mask |= $bit_mask;
            for my $j (0 .. $r - 1) {
                my $s = $sum[$j] + $v->[$j];
                $s -= $moduli_ref->[$j] if $s >= $moduli_ref->[$j];
                $sum[$j] = $s;
            }
        }

        $cb->($mask, \@sum);
    }
    return;
}

# ---------------------------------------------------------------------------
# Solve sum_{i in S} v_i == target_vec in Z/m_1 x ... x Z/m_r (|S| >= 2)
# ---------------------------------------------------------------------------

sub solve_abelian_subset_sum ($vecs_ref, $moduli_ref, $target_vec, $sub_bits, $left_limit, $shuffles) {
    my $n = scalar(@$vecs_ref);
    my $r = scalar(@$moduli_ref);
    return undef if $n < 4;

    my $group_size = 1;
    for my $m (@$moduli_ref) {
        $group_size *= $m;
        last if $group_size > 1e15;
    }

    # Fast path for small groups: 1-stage Gray-code Meet-in-the-Middle
    if ($group_size <= 5_000_000) {
        my $mid = int($n / 2);
        $mid = $sub_bits if $mid > $sub_bits;
        my $rmid = $n - $mid;
        $rmid = $sub_bits if $rmid > $sub_bits;

        my @left  = (0 .. $mid - 1);
        my @right = ($n - $rmid .. $n - 1);

        my %table;
        walk_gray_subsets(
            \@left,
            $vecs_ref,
            $moduli_ref,
            sub ($mask, $sum) {
                my $key = pack('L*', @$sum);
                if (!exists $table{$key}) {
                    $table{$key} = $mask;
                }
                else {
                    my $old_cnt = unpack('%32b*', pack('L', $table{$key}));
                    if ($old_cnt < 2) {
                        my $new_cnt = unpack('%32b*', pack('L', $mask));
                        $table{$key} = $mask if $new_cnt >= 2;
                    }
                }
            }
        );

        my $found;
        walk_gray_subsets(
            \@right,
            $vecs_ref,
            $moduli_ref,
            sub ($mask_R, $sum_R) {
                return if defined $found;
                my @need = map {
                    my $d = $target_vec->[$_] - $sum_R->[$_];
                    $d += $moduli_ref->[$_] if $d < 0;
                    $d;
                } 0 .. $r - 1;
                my $key = pack('L*', @need);
                if (exists $table{$key}) {
                    my @chosen = (decode_mask(\@left, $table{$key}), decode_mask(\@right, $mask_R));
                    $found = \@chosen if @chosen >= 2;
                }
            }
        );

        return $found;
    }

    my $k_max = int($n / 4);
    $k_max = $sub_bits if $k_max > $sub_bits;
    return undef if $k_max < 3;

    my $L     = 1 << $k_max;
    my $split = 1;
    my $prod1 = $moduli_ref->[0];
    while ($split < $r - 1) {
        my $next_prod = $prod1 * $moduli_ref->[$split];
        last if abs(log($next_prod / $L)) >= abs(log($prod1 / $L)) && $prod1 >= $L / 2;
        $prod1 = $next_prod;
        ++$split;
    }

    my @b1 = (0 .. $split - 1);
    my @b2 = ($split .. $r - 1);

    for my $trial (1 .. $shuffles) {
        my @perm = ($trial == 1) ? (0 .. $n - 1) : shuffle(0 .. $n - 1);
        my $q_sz = int($n / 4);
        my $k    = ($q_sz < $sub_bits) ? $q_sz : $sub_bits;

        my @Q1 = @perm[0 .. $k - 1];
        my @Q2 = @perm[$q_sz .. $q_sz + $k - 1];
        my @Q3 = @perm[2 * $q_sz .. 2 * $q_sz + $k - 1];
        my @Q4 = @perm[3 * $q_sz .. 3 * $q_sz + $k - 1];

        my %H1;
        walk_gray_subsets(
            \@Q1,
            $vecs_ref,
            $moduli_ref,
            sub ($mask1, $sum1) {
                my $k1     = pack('L*', @{$sum1}[@b1]);
                my $bucket = ($H1{$k1} //= []);
                push @$bucket, [pack('L*', @{$sum1}[@b2]), $mask1] if @$bucket < 12;
            }
        );

        my %H_left;
        my $left_count = 0;
        walk_gray_subsets(
            \@Q2,
            $vecs_ref,
            $moduli_ref,
            sub ($mask2, $sum2) {
                return if $left_count >= $left_limit;
                my @need1 = map {
                    my $d = $moduli_ref->[$_] - $sum2->[$_];
                    $d == $moduli_ref->[$_] ? 0 : $d;
                } @b1;
                my $bucket = $H1{pack('L*', @need1)} or return;

                my @s2_b2 = @{$sum2}[@b2];
                for my $entry (@$bucket) {
                    last if $left_count >= $left_limit;
                    my @s1_b2 = unpack('L*', $entry->[0]);
                    my @sum_b2;
                    for my $idx (0 .. $#b2) {
                        my $j = $b2[$idx];
                        my $s = $s1_b2[$idx] + $s2_b2[$idx];
                        $s -= $moduli_ref->[$j] if $s >= $moduli_ref->[$j];
                        push @sum_b2, $s;
                    }
                    my $k2 = pack('L*', @sum_b2);
                    if (!exists $H_left{$k2}) {
                        $H_left{$k2} = pack('LL', $entry->[1], $mask2);
                        ++$left_count;
                    }
                }
            }
        );

        undef %H1;
        next if !$left_count;

        my %H3;
        walk_gray_subsets(
            \@Q3,
            $vecs_ref,
            $moduli_ref,
            sub ($mask3, $sum3) {
                my $k1     = pack('L*', @{$sum3}[@b1]);
                my $bucket = ($H3{$k1} //= []);
                push @$bucket, [pack('L*', @{$sum3}[@b2]), $mask3] if @$bucket < 12;
            }
        );

        my $found;
        walk_gray_subsets(
            \@Q4,
            $vecs_ref,
            $moduli_ref,
            sub ($mask4, $sum4) {
                return if defined $found;
                my @need1 = map {
                    my $d = $target_vec->[$_] - $sum4->[$_];
                    $d += $moduli_ref->[$_] if $d < 0;
                    $d;
                } @b1;
                my $bucket = $H3{pack('L*', @need1)} or return;

                my @s4_b2 = @{$sum4}[@b2];
                for my $entry (@$bucket) {
                    my @s3_b2 = unpack('L*', $entry->[0]);
                    my @need2;
                    for my $idx (0 .. $#b2) {
                        my $j = $b2[$idx];
                        my $d = $target_vec->[$j] - $s3_b2[$idx] - $s4_b2[$idx];
                        $d += $moduli_ref->[$j] while $d < 0;
                        push @need2, $d;
                    }
                    my $k2 = pack('L*', @need2);
                    if (exists $H_left{$k2}) {
                        my ($mask1, $mask2) = unpack('LL', $H_left{$k2});
                        my @chosen = (decode_mask(\@Q1, $mask1), decode_mask(\@Q2, $mask2), decode_mask(\@Q3, $entry->[1]), decode_mask(\@Q4, $mask4),);
                        if (@chosen >= 2) {
                            $found = \@chosen;
                            return;
                        }
                    }
                }
            }
        );

        return $found if defined $found;
    }

    return undef;
}

# ---------------------------------------------------------------------------
# Independent verification of Baillie-PSW counterexample
# ---------------------------------------------------------------------------

sub verify_bpsw_counterexample ($N, $factors_ref) {
    my @factors = sort { Rmpz_cmp($a, $b) } @$factors_ref;
    return 0 if @factors < 2;

    my $prod = Rmpz_init_set_ui(1);
    for my $i (0 .. $#factors) {
        my $p = $factors[$i];
        return 0 if !mpz_is_prime($p);
        return 0 if $i > 0 && Rmpz_cmp($p, $factors[$i - 1]) == 0;
        Rmpz_mul($prod, $prod, $p);
    }
    return 0 if Rmpz_cmp($prod, $N) != 0;

    my $ns = z_str($N);
    return 0 if is_prime($ns);
    return 0 if !is_strong_pseudoprime($ns, 2);
    return 0 if !is_strong_lucas_pseudoprime($ns);

    return 1;
}

# ---------------------------------------------------------------------------
# Continuous expanding-space driver
# ---------------------------------------------------------------------------

sub log10_group_order ($moduli_ref) {
    my $sum = 0;
    $sum += log($_) / log(10) for @$moduli_ref;
    return $sum;
}

sub search_continuously () {
    my $t0 = time();
    my %prime_seen;
    my @raw_pool;

    my $step = 1;
    while (1) {
        my $cfg = make_step_config($step);
        my ($M_minus, $M_plus, $plus_spec, $small_coprime_prod) =
          build_moduli($cfg->{q_minus}, $cfg->{max_plus}, $step);

        my ($total_divs, $new_t1, $new_t2) =
          expand_bpsw_primes($cfg->{q_minus}, $M_minus, $M_plus, $plus_spec, $small_coprime_prod, $cfg->{max_d_plus}, \%prime_seen, \@raw_pool);

        # Partition candidate primes by (v2(ord_2(p)), v2(omega_5(p)))
        my %buckets;
        for my $it (@raw_pool) {
            my $key = "$it->{v2}:$it->{w2}";
            push @{$buckets{$key}}, $it;
        }

        my @valid_keys = sort { scalar(@{$buckets{$b}}) <=> scalar(@{$buckets{$a}}) }
          grep {
            my $b = $buckets{$_};
            @$b >= 10 && scalar(grep { $_->{c5} == 1 } @$b) >= 1
          } keys %buckets;

        printf STDERR "[Step %d | %.2f s] divs=%d, +type1=%d, +type2=%d, total_pool=%d, valid_buckets=%d\n",
          $step, time() - $t0, $total_divs, $new_t1, $new_t2, scalar(@raw_pool), scalar(@valid_keys);

        for my $bkey (@valid_keys) {
            my $bucket = $buckets{$bkey};
            for my $min_occ (6, 5, 4, 3, 2) {
                my $clean_items = prune_bucket($bucket, $min_occ);
                next if @$clean_items < 10;

                my ($M_clean, $target, $moduli, $target_vec, $vecs) = build_group_vectors($clean_items);
                next if !defined $vecs;

                my $log10_g = log10_group_order($moduli);
                next if $log10_g > 19.2;

                printf STDERR "  -> bucket=(%s), min_occ=%d: pool=%d, coords=%d, log10(|G|)=%.2f\n",
                  $bkey, $min_occ, scalar(@$clean_items), scalar(@$moduli), $log10_g;

                my $chosen_idx = solve_abelian_subset_sum($vecs, $moduli, $target_vec, $cfg->{sub_bits}, $cfg->{left_limit}, $cfg->{shuffles});
                next if !defined $chosen_idx;

                my @factors = map { $clean_items->[$_]{p} } sort { $a <=> $b } @$chosen_idx;
                my $N       = Rmpz_init_set_ui(1);
                Rmpz_mul($N, $N, $_) for @factors;

                warn "Internal verification failed!\n" if !verify_bpsw_counterexample($N, \@factors);

                printf STDERR "SOLVED at step %d in %.2f s!\n", $step, time() - $t0;
                return ($N, \@factors);
            }
        }

        ++$step;
    }
}

my ($N, $factors) = search_continuously();

say "Number of prime factors : ", scalar(@$factors);
say "Decimal digits of N     : ", Rmpz_sizeinbase($N, 10);
say "Bit length of N         : ", Rmpz_sizeinbase($N, 2);
say "Prime factors           : ", join(' * ', map { z_str($_) } @$factors);
say "N = ",                       z_str($N);
