#!/usr/bin/env perl

use v5.36;
use strict;
use warnings;

use IO::Handle;
use List::Util  qw(shuffle);
use Time::HiRes qw(time);

use Math::GMPz        qw(:mpz);
use Math::Prime::Util qw(primes factor_exp is_prime znprimroot kronecker mulmod);
use Math::Prime::Util::GMP;

STDOUT->autoflush(1);
STDERR->autoflush(1);

# Upper bound on prime-power coordinate modulus q^e:
# Keeps all group moduli < 2^19 (safe for 32-bit IVs and bounded discrete-log tables)
use constant MAX_QE => 500_000;

# ---------------------------------------------------------------------------
# GMP helpers (32-bit and 64-bit safe)
# ---------------------------------------------------------------------------

sub z_from_dec ($s) {
    my $z = Rmpz_init();
    Rmpz_set_str($z, "$s", 10);
    return $z;
}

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

# ---------------------------------------------------------------------------
# Build a smoothness-ranked list of primes >= 5 and construct step parameters
# ---------------------------------------------------------------------------

my @RANKED_PRIMES = do {
    my @ps = grep { $_ >= 5 } @{primes(5, 20_000)};
    sort { greatest_prime_factor($a - 1) <=> greatest_prime_factor($b - 1) || $a <=> $b }
      @ps;
};

# Reserve small primes q == 5 (mod 6) for M_+ (where p + 1 is smooth)
my %RESERVED_PLUS = map  { $_ => 1 } (5, 11, 17, 23, 29, 41, 47, 53, 59, 71, 83, 89, 101, 107, 113);
my @Q_MINUS_POOL  = grep { !$RESERVED_PLUS{$_} } @RANKED_PRIMES;

sub make_step_config ($step) {
    my $num_q_minus = 12 + int(1.5 * $step);
    $num_q_minus = scalar(@Q_MINUS_POOL) if $num_q_minus > @Q_MINUS_POOL;

    my $e2 = 4 + int(($step + 1) / 3);
    $e2 = 12 if $e2 > 12;

    my $e3 = 2 + int(($step + 2) / 4);
    $e3 = 8 if $e3 > 8;

    my @q_minus = ([2, $e2], [3, $e3]);
    for my $i (0 .. $num_q_minus - 1) {
        my $q = $Q_MINUS_POOL[$i];
        my $exp =
            ($i < 2 && $step >= 2) ? 2
          : ($i < 4 && $step >= 5) ? 2
          : ($i < 6 && $step >= 9) ? 2
          :                          1;
        push @q_minus, [$q, $exp];
    }

    my $max_plus = 600 + 350 * $step;
    $max_plus = 15_000 if $max_plus > 15_000;

    # Power-of-two subset budget per quarter (2^17 = 131,072 .. 2^19 = 524,288)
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
    my $hi_p2     = 89 + 15 * $step;

    for my $q (@{primes(3, $max_prime_plus)}) {
        next if $in_minus{$q};
        my $exp = ($q <= $hi_p3) ? 3 : ($q <= $hi_p2) ? 2 : 1;
        Rmpz_ui_pow_ui($qe, $q, $exp);
        Rmpz_mul($M_plus, $M_plus, $qe);
        push @plus_spec, [$q, $exp];
    }

    # Precompute product of small primes <= 2000 coprime to M_minus * M_plus
    # for rapid composite rejection before BPSW primality testing
    my %in_either          = (%in_minus, map { $_->[0] => 1 } @plus_spec);
    my $small_coprime_prod = Rmpz_init_set_ui(1);
    for my $r (@{primes(3, 2000)}) {
        next if $in_either{$r};
        Rmpz_mul_ui($small_coprime_prod, $small_coprime_prod, $r);
    }

    return ($M_minus, $M_plus, \@plus_spec, $small_coprime_prod);
}

# ---------------------------------------------------------------------------
# Factor (p + 1) using only the known prime factors of M_plus (32-bit safe)
# ---------------------------------------------------------------------------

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

# ---------------------------------------------------------------------------
# Generate doubly smooth primes p with (p - 1) | M_minus and (p + 1) | M_plus
# ---------------------------------------------------------------------------

sub expand_doubly_smooth_primes ($q_minus_spec, $M_minus, $M_plus, $plus_spec_ref, $small_coprime_prod, $seen_ref, $pool_ref, $pm1_fac_ref, $pp1_fac_ref) {

    # Sort prime powers ascending so small primes prune d == -2 (mod q) near root
    my @sorted_spec = sort { $a->[0] <=> $b->[0] } @$q_minus_spec;

    my @primes_q;
    my @powers;
    my @exps;
    my $total_divs = 1;

    for my $pe (@sorted_spec) {
        my ($q, $e) = @$pe;
        my $min_e = ($q == 2) ? 2 : ($q == 3) ? 1 : 0;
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
    my $new_found = 0;
    my @cur_fac;

    my $dfs = sub ($idx) {
        my $d = $d_stack[$idx];

        if ($idx == $n) {
            Rmpz_add_ui($p,   $d, 1);
            Rmpz_add_ui($pp1, $d, 2);

            # Fast GMP divisibility checks
            return if !Rmpz_divisible_p($M_plus, $pp1);
            return if Rmpz_divisible_p($M_minus, $p);
            return if Rmpz_divisible_p($M_plus,  $p);

            my $ps = z_str($p);
            return if exists $seen_ref->{$ps};

            # Reject composites divisible by primes <= 2000 outside M_minus * M_plus
            if (Rmpz_cmp_ui($p, 2000) > 0) {
                Rmpz_gcd($g_tmp, $p, $small_coprime_prod);
                return if Rmpz_cmp_ui($g_tmp, 1) != 0;
            }

            return if !mpz_is_prime($p);

            my $p_copy = Rmpz_init_set($p);
            $seen_ref->{$ps} = 1;
            push @$pool_ref,    $p_copy;
            push @$pm1_fac_ref, [map { [$_->[0], $_->[1]] } @cur_fac];
            push @$pp1_fac_ref, factor_pp1($p_copy, $plus_spec_ref);
            ++$new_found;
            return;
        }

        my $q       = $primes_q[$idx];
        my $pw_list = $powers[$idx];
        my $ex_list = $exps[$idx];
        my $next_d  = $d_stack[$idx + 1];

        for my $i (0 .. $#$pw_list) {
            my $e = $ex_list->[$i];

            # Modular pruning: if q >= 5 and e == 0, q never divides d later.
            # Since gcd(q, M_+) = 1, d == -2 (mod q) implies q | (p + 1), impossible.
            if ($e == 0 && $q >= 5) {
                next if Rmpz_fdiv_ui($d, $q) == $q - 2;
                Rmpz_set($next_d, $d);
                __SUB__->($idx + 1);
            }
            else {
                Rmpz_mul($next_d, $d, $pw_list->[$i]);
                push @cur_fac, [$q, $e] if $e > 0;
                __SUB__->($idx + 1);
                pop @cur_fac if $e > 0;
            }
        }
        return;
    };

    $dfs->(0);

    # Keep pool and factorizations synchronized in ascending order of p
    if ($new_found > 0) {
        my @order = sort { Rmpz_cmp($pool_ref->[$a], $pool_ref->[$b]) } 0 .. $#$pool_ref;
        @$pool_ref    = @{$pool_ref}[@order];
        @$pm1_fac_ref = @{$pm1_fac_ref}[@order];
        @$pp1_fac_ref = @{$pp1_fac_ref}[@order];
    }

    return ($total_divs, $new_found);
}

# ---------------------------------------------------------------------------
# Prune primes introducing rare factors and collapse cyclic subgroups
# ---------------------------------------------------------------------------

sub prune_and_collapse ($pool_ref, $pm1_fac_ref, $pp1_fac_ref, $min_occ, $collapse_mode) {
    my @pool   = @$pool_ref;
    my @active = (0 .. $#pool);

    # Mode 1: collapse odd primes q || L_+ to {+-1} mod q (or QR mod q when q == 1 mod 4)
    if ($collapse_mode >= 1) {
        my %max_exp_plus;
        for my $idx (@active) {
            for my $pe (@{$pp1_fac_ref->[$idx]}) {
                my ($q, $e) = @$pe;
                next                   if $q == 2;
                $max_exp_plus{$q} = $e if !defined($max_exp_plus{$q}) || $e > $max_exp_plus{$q};
            }
        }
        for my $q (sort { $b <=> $a } keys %max_exp_plus) {
            next if $max_exp_plus{$q} != 1 || $q <= 11;
            my @filtered = grep {
                my $r = Rmpz_fdiv_ui($pool[$_], $q);
                $r == 1 || $r == $q - 1;
            } @active;
            if (@filtered >= 72) {
                @active = @filtered;
            }
            elsif (($q & 3) == 1) {

                # -1 is a quadratic residue mod q when q == 1 (mod 4), halving modulus
                my @qr_filtered = grep { kronecker(Rmpz_fdiv_ui($pool[$_], $q), $q) == 1; } @active;
                @active = @qr_filtered if @qr_filtered >= 72;
            }
        }
    }

    # Mode 2: collapse odd primes q || L_- to quadratic residues mod q (order (q-1)/2)
    if ($collapse_mode >= 2) {
        my %max_exp_minus;
        for my $idx (@active) {
            for my $pe (@{$pm1_fac_ref->[$idx]}) {
                my ($q, $e) = @$pe;
                next                    if $q <= 3;
                $max_exp_minus{$q} = $e if !defined($max_exp_minus{$q}) || $e > $max_exp_minus{$q};
            }
        }
        for my $q (sort { $b <=> $a } keys %max_exp_minus) {
            next if $max_exp_minus{$q} != 1 || $q <= 13;
            my @filtered = grep { kronecker(Rmpz_fdiv_ui($pool[$_], $q), $q) == 1; } @active;
            @active = @filtered if @filtered >= 72;
        }
    }

    # Iteratively prune primes carrying rare prime factors in (p - 1)(p + 1)
    while (@active >= 16) {
        my %occ;
        for my $idx (@active) {
            my %seen_q;
            $seen_q{$_->[0]} = 1 for @{$pm1_fac_ref->[$idx]}, @{$pp1_fac_ref->[$idx]};
            for my $q (keys %seen_q) {
                next if $q == 2;
                $occ{$q}++;
            }
        }

        my %bad_q = map { $_ => 1 } grep { $occ{$_} < $min_occ } keys %occ;
        last if !%bad_q;

        my @next_active;
        for my $idx (@active) {
            my $drop = 0;
            for my $pe (@{$pm1_fac_ref->[$idx]}, @{$pp1_fac_ref->[$idx]}) {
                if ($bad_q{$pe->[0]}) {
                    $drop = 1;
                    last;
                }
            }
            push @next_active, $idx if !$drop;
        }
        @active = @next_active;
    }

    my @clean_primes  = map { $pool[$_] } @active;
    my @clean_pm1_fac = map { $pm1_fac_ref->[$_] } @active;
    my @clean_pp1_fac = map { $pp1_fac_ref->[$_] } @active;

    my $L_minus = Rmpz_init_set_ui(1);
    my $L_plus  = Rmpz_init_set_ui(1);
    my $tmp     = Rmpz_init();
    for my $p (@clean_primes) {
        Rmpz_sub_ui($tmp, $p, 1);
        Rmpz_lcm($L_minus, $L_minus, $tmp);
        Rmpz_add_ui($tmp, $p, 1);
        Rmpz_lcm($L_plus, $L_plus, $tmp);
    }

    return (\@clean_primes, \@clean_pm1_fac, \@clean_pp1_fac, $L_minus, $L_plus);
}

# ---------------------------------------------------------------------------
# Compute CRT target and reduced discrete-log vectors in (Z / M_clean Z)^x
# ---------------------------------------------------------------------------

sub gcd_int ($a, $b) {
    while ($b != 0) {
        ($a, $b) = ($b, $a % $b);
    }
    return $a;
}

sub build_group_vectors ($primes_ref, $pm1_fac_ref, $pp1_fac_ref, $L_minus, $L_plus) {
    my $g = Rmpz_init();
    Rmpz_gcd($g, $L_minus, $L_plus);
    return undef if Rmpz_cmp_ui($g, 2) != 0;

    # Solve N == 1 (mod 2A), N == -1 (mod 2B) where L_- = 2A, L_+ = 2B
    my $A = Rmpz_init();
    my $B = Rmpz_init();
    Rmpz_fdiv_q_2exp($A, $L_minus, 1);
    Rmpz_fdiv_q_2exp($B, $L_plus,  1);

    my $u = Rmpz_init();
    Rmpz_invert($u, $A, $B) or return undef;
    Rmpz_sub($u, $B, $u);    # u = -A^(-1) mod B

    my $M_clean = Rmpz_init();
    Rmpz_lcm($M_clean, $L_minus, $L_plus);

    my $target = Rmpz_init_set_ui(1);
    my $term   = Rmpz_init();
    Rmpz_mul($term, $L_minus, $u);
    Rmpz_add($target, $target, $term);
    Rmpz_mod($target, $target, $M_clean);

    # Derive prime factorization of M_clean = lcm(L_-, L_+) from active factor lists
    my %m_exp;
    for my $fac_list (@$pm1_fac_ref, @$pp1_fac_ref) {
        for my $pe (@$fac_list) {
            my ($q, $e) = @$pe;
            $m_exp{$q} = $e if !defined($m_exp{$q}) || $e > $m_exp{$q};
        }
    }

    my @coords;
    for my $q (sort { $a <=> $b } keys %m_exp) {
        my $e = $m_exp{$q};
        next if $q == 2 && $e <= 2;

        # Compute q^e safely within MAX_QE (guaranteed < 2^31 for 32-bit Perl/GMP)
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
        for my $p (@$primes_ref) {
            my $xl = $tbl{Rmpz_fdiv_ui($p, $qe)};
            return undef if !defined $xl;
            push @p_logs, $xl;
            $sub_gcd = gcd_int($sub_gcd, $xl) if $sub_gcd > 1 && $xl > 0;
        }

        # Subgroup reachability check & automatic modulus reduction
        if ($sub_gcd > 1) {
            return undef if ($t_log % $sub_gcd) != 0;
            $ord = int($ord / $sub_gcd);
            next if $ord == 1;    # trivially satisfied coordinate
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

    return undef if !@coords;

    # Sort coordinates by ascending modulus so Block 1 packs small factors first
    @coords = sort { $a->{mod} <=> $b->{mod} } @coords;

    my $n          = scalar(@$primes_ref);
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

# Enumerate all 2^k subsets of $indices_ref in Gray-code order, invoking $cb->($mask, \@sum)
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

        # Find lowest set bit of $step
        my $bit = 0;
        my $t   = $step;
        while (($t & 1) == 0) {
            $t >>= 1;
            ++$bit;
        }

        my $bit_mask = 1 << $bit;
        my $v        = $q_vecs[$bit];

        if ($mask & $bit_mask) {

            # Remove element $bit: subtract $v mod $moduli
            $mask ^= $bit_mask;
            for my $j (0 .. $r - 1) {
                my $s = $sum[$j] - $v->[$j];
                $s += $moduli_ref->[$j] if $s < 0;
                $sum[$j] = $s;
            }
        }
        else {
            # Add element $bit: add $v mod $moduli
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
# Solve sum_{i in S} v_i == target_vec in Z/m_1 x ... x Z/m_r
# ---------------------------------------------------------------------------

sub solve_abelian_subset_sum ($vecs_ref, $moduli_ref, $target_vec, $sub_bits, $left_limit, $shuffles) {
    my $n = scalar(@$vecs_ref);
    my $r = scalar(@$moduli_ref);
    return undef if $n < 6;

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
                    # Prefer masks with >= 3 elements so size-1/2 subsets never shadow valid solutions
                    my $old_cnt = unpack('%32b*', pack('L', $table{$key}));
                    if ($old_cnt < 3) {
                        my $new_cnt = unpack('%32b*', pack('L', $mask));
                        $table{$key} = $mask if $new_cnt >= 3;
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
                    $found = \@chosen if @chosen >= 3;
                }
            }
        );

        return $found;
    }

    # Choose Block 1 size M1 closest to L = 2^k so L^2 / M1 ~ L
    my $k_max = int($n / 4);
    $k_max = $sub_bits if $k_max > $sub_bits;
    return undef if $k_max < 4;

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

        # Stage 1A: hash Q1 on Block 1, then match Q2 on Block 1 -> %H_left on Block 2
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

        # Free %H1 immediately to keep peak RAM minimal
        undef %H1;
        next if !$left_count;

        # Stage 1B: hash Q3 on Block 1, then match Q4 against %H_left on Block 2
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
                        if (@chosen >= 3) {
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
# Independent Korselt verification of both Carmichael & Lucas-Carmichael
# ---------------------------------------------------------------------------

sub verify_solution ($N, $factors_ref) {
    my @factors = sort { Rmpz_cmp($a, $b) } @$factors_ref;
    return 0 if @factors < 3;

    my $prod = Rmpz_init_set_ui(1);
    my $Nm1  = Rmpz_init();
    my $Np1  = Rmpz_init();
    my $pm1  = Rmpz_init();
    my $pp1  = Rmpz_init();

    Rmpz_sub_ui($Nm1, $N, 1);
    Rmpz_add_ui($Np1, $N, 1);

    for my $i (0 .. $#factors) {
        my $p = $factors[$i];
        return 0 if !mpz_is_prime($p);
        return 0 if $i > 0 && Rmpz_cmp($p, $factors[$i - 1]) == 0;

        Rmpz_sub_ui($pm1, $p, 1);
        Rmpz_add_ui($pp1, $p, 1);

        return 0 if !Rmpz_divisible_p($Nm1, $pm1);
        return 0 if !Rmpz_divisible_p($Np1, $pp1);

        Rmpz_mul($prod, $prod, $p);
    }

    return Rmpz_cmp($prod, $N) == 0 ? 1 : 0;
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
    my (@raw_primes, @raw_pm1_fac, @raw_pp1_fac);

    my $step = 1;
    while (1) {
        my $cfg = make_step_config($step);
        my ($M_minus, $M_plus, $plus_spec, $small_coprime_prod) =
          build_moduli($cfg->{q_minus}, $cfg->{max_plus}, $step);

        my ($total_divs, $new_found) =
          expand_doubly_smooth_primes($cfg->{q_minus}, $M_minus,     $M_plus,       $plus_spec, $small_coprime_prod,
                                      \%prime_seen,    \@raw_primes, \@raw_pm1_fac, \@raw_pp1_fac);

        printf STDERR "[Step %d | %.2f s] divisors=%d, +new_primes=%d, total_pool=%d (max_plus=%d)\n",
          $step, time() - $t0, $total_divs, $new_found, scalar(@raw_primes), $cfg->{max_plus};

        if (@raw_primes >= 16) {
            for my $collapse_mode (2, 1, 0) {
                for my $min_occ (8, 6, 5, 4, 3) {
                    my ($clean_primes, $clean_pm1, $clean_pp1, $L_minus, $L_plus) =
                      prune_and_collapse(\@raw_primes, \@raw_pm1_fac, \@raw_pp1_fac, $min_occ, $collapse_mode);

                    next if @$clean_primes < 16;

                    my ($M_clean, $target, $moduli, $target_vec, $vecs) = build_group_vectors($clean_primes, $clean_pm1, $clean_pp1, $L_minus, $L_plus);
                    next if !defined $vecs;

                    my $log10_g = log10_group_order($moduli);
                    next if $log10_g > 19.2;

                    printf STDERR "  -> trying collapse=%d, min_occ=%d: pool=%d, coords=%d, log10(|G|)=%.2f\n",
                      $collapse_mode, $min_occ, scalar(@$clean_primes), scalar(@$moduli), $log10_g;

                    my $chosen_idx = solve_abelian_subset_sum($vecs, $moduli, $target_vec, $cfg->{sub_bits}, $cfg->{left_limit}, $cfg->{shuffles});
                    next if !defined $chosen_idx;

                    my @factors = map { $clean_primes->[$_] } sort { $a <=> $b } @$chosen_idx;
                    my $N       = Rmpz_init_set_ui(1);
                    Rmpz_mul($N, $N, $_) for @factors;

                    die "Internal verification failed!\n" if !verify_solution($N, \@factors);

                    printf STDERR "SOLVED at step %d in %.2f s!\n", $step, time() - $t0;
                    return ($N, \@factors);
                }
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
