#!/usr/bin/env perl

# Smallest k with n distinct prime factors such that:
#   (1) 2^(k-1) == 1 (mod k), and
#   (2) (p - 1) does not divide (k - 1) for every prime p | k.
#
# Requires: Math::GMPz, Math::Prime::Util, and Math::Prime::Util::GMP.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz             qw(:mpz);
use Math::Prime::Util      qw(:all);
use Math::Prime::Util::GMP ();

prime_set_config(bigint => 'Math::GMPz');

use constant {
              ULONG_MAX       => do { Math::GMPz::Rmpz_fits_ulong_p(Math::GMPz::Rmpz_init_set_str(~0, 10))        ? ~0 : 0xffffffff },
              IS_64BIT_UV     => do { Math::GMPz::Rmpz_sizeinbase(Math::GMPz::Rmpz_init_set_str(~0, 10), 2) == 64 ? 1  : 0 },
              SMALL_L_CUTOFF  => 25_000,
              SMALL_L_P_LIMIT => 300_000,
             };

# Product of odd primes 3..29 (32-bit UV) or 3..53 (64-bit UV) for fast Rmpz_gcd_ui filtering.
my $SMALL_PRIMORIAL_UV    = IS_64BIT_UV ? 16294579238595022365 : 3234846615;
my $SMALL_PRIMORIAL_MAX_P = IS_64BIT_UV ? 53                   : 29;

# Global reusable cache of eligible odd primes p >= 17 with (p - 1) not dividing lcm(2, ord_p(2)).
my (@ELIG_PRIMES, @ELIG_ORDERS, @ELIG_PM1);
my $elig_scanned_uv  = 5;
my $elig_scanned_mpz = undef;

# Global cache of valid base-2 Wieferich primes: [$prime, $max_exp, $order_mpz, $pm1].
# Below 2^64, only 1093 (z=364, e_max=2) and 3511 (z=1755, e_max=2) are base-2 Wieferich primes,
# and 3511 is excluded because 3511 - 1 = 3510 = lcm(2, 1755).
my @WIEFERICH_PRIMES = ([1093, 2, Rmpz_init_set_ui(364), 1092]);
my $wief_scanned_uv  = IS_64BIT_UV ? ~0    : 0;
my $wief_scanned_mpz = IS_64BIT_UV ? undef : Rmpz_init_set_str('18446744073709551615', 10);

my $TWO = Rmpz_init_set_ui(2);

# Phase 1: Fast Small-L Divisor-Pool Solver.
# Finds the exact minimum among all valid k whose order-LCM L <= SMALL_L_CUTOFF
# and whose prime factors are <= SMALL_L_P_LIMIT, seeding ultra-tight upper bounds
# for Phase 2 before the general branch-and-bound search begins.
sub build_small_L_bounds ($max_n) {
    my %primes_by_L0;
    my $p = 13;
    while (1) {
        $p = next_prime($p);
        last if $p > SMALL_L_P_LIMIT;
        my $z  = znorder(2, $p);
        my $L0 = ($z & 1) ? (2 * $z) : $z;
        next if $L0 > SMALL_L_CUTOFF || ($L0 % ($p - 1)) == 0;
        push @{$primes_by_L0{$L0}}, $p;
    }

    my @pools;
    for my $d (keys %primes_by_L0) {
        my $plist = $primes_by_L0{$d};
        for (my $L = $d ; $L <= SMALL_L_CUTOFF ; $L += $d) {
            for my $pr (@$plist) {
                push @{$pools[$L]}, $pr if ($L % ($pr - 1)) != 0;
            }
        }
    }

    my %best_ub;
    my $cand_n       = Rmpz_init();
    my $cand_m1      = Rmpz_init();
    my $wief_1093_sq = Rmpz_init_set_ui(1093 * 1093);

    for (my $L = 8 ; $L <= SMALL_L_CUTOFF ; $L += 2) {
        my $pool        = $pools[$L] or next;
        my $has_1093_sq = (($L % 364) == 0 && ($L % 1092) != 0) ? 1 : 0;
        my $max_avail   = @$pool + ($has_1093_sq ? 1 : 0);
        next if $max_avail < 2;

        @$pool = sort { $a <=> $b } @$pool;

        my %by_mod;
        for my $idx (0 .. $#$pool) {
            push @{$by_mod{$pool->[$idx] % $L}}, [$idx, $pool->[$idx]];
        }

        my $upper_n = $max_n < $max_avail ? $max_n : $max_avail;
        for my $n (2 .. $upper_n) {
            my $ub = $best_ub{$n};

            # Quick lower-bound check on smallest possible product in this pool.
            if (defined $ub && @$pool >= $n) {
                my $lb = Rmpz_init_set_ui(1);
                Rmpz_mul_ui($lb, $lb, $pool->[$_]) for 0 .. $n - 1;
                next if Rmpz_cmp($lb, $ub) >= 0;
            }

            my @chosen_pm1;
            my $skip_1093 = 0;

            my $search_pool = sub ($idx, $left, $prod_mpz) {
                if ($left == 1) {
                    return if Rmpz_gcd_ui($cand_m1, $prod_mpz, $L) != 1;
                    my $prod_mod = Rmpz_fdiv_ui($prod_mpz, $L);
                    my $req_mod  = invmod($prod_mod, $L);
                    my $bucket   = $by_mod{$req_mod} or return;

                    for my $entry (@$bucket) {
                        my ($p_idx, $pr) = @$entry;
                        next if $p_idx < $idx || ($skip_1093 && $pr == 1093);
                        Rmpz_mul_ui($cand_n, $prod_mpz, $pr);
                        last if defined($ub) && Rmpz_cmp($cand_n, $ub) >= 0;

                        Rmpz_sub_ui($cand_m1, $cand_n, 1);
                        next if Rmpz_divisible_ui_p($cand_m1, $pr - 1);

                        my $ok = 1;
                        for my $rm1 (@chosen_pm1) {
                            if (Rmpz_divisible_ui_p($cand_m1, $rm1)) {
                                $ok = 0;
                                last;
                            }
                        }
                        if ($ok) {
                            $ub = Rmpz_init_set($cand_n);
                            $best_ub{$n} = $ub;
                            last;
                        }
                    }
                    return;
                }

                return if $idx + $left > @$pool;

                if (defined $ub) {
                    my $lb = Rmpz_init_set($prod_mpz);
                    for my $j (0 .. $left - 1) {
                        Rmpz_mul_ui($lb, $lb, $pool->[$idx + $j]);
                        return if Rmpz_cmp($lb, $ub) >= 0;
                    }
                }

                my $limit_i = @$pool - $left;
                for my $i ($idx .. $limit_i) {
                    my $pr = $pool->[$i];
                    next if $skip_1093 && $pr == 1093;

                    my $next_prod = Rmpz_init_set($prod_mpz);
                    Rmpz_mul_ui($next_prod, $next_prod, $pr);
                    if (defined $ub) {
                        my $min_end = Rmpz_init_set($next_prod);
                        for my $j (1 .. $left - 1) {
                            Rmpz_mul_ui($min_end, $min_end, $pool->[$i + $j]);
                        }
                        last if Rmpz_cmp($min_end, $ub) >= 0;
                    }

                    push @chosen_pm1, $pr - 1;
                    __SUB__->($i + 1, $left - 1, $next_prod);
                    pop @chosen_pm1;
                }
            };

            # Squarefree combinations in S(L).
            if (@$pool >= $n) {
                $search_pool->(0, $n, Rmpz_init_set_ui(1));
            }

            # Combinations containing 1093^2.
            if ($has_1093_sq && @$pool >= $n - 1 && $n >= 2) {
                $skip_1093  = 1;
                @chosen_pm1 = (1092);
                $search_pool->(0, $n - 1, $wief_1093_sq);
            }
        }
    }

    return \%best_ub;
}

# Phase 2: Exact Branch-and-Bound Search proving optimality below seeded upper bound.
sub smallest_non_carmichael_psp2 ($num_factors, $seed_ub = undef) {
    die "num_factors must be >= 2\n" if $num_factors < 2;

    my $best_solution;
    my $win_low     = Rmpz_init_set_ui(4);
    my $upper_bound = Rmpz_init();

    # Pre-allocated GMP scratch registers.
    my ($tmp, $tmp2, $tmp3, $rem_mpz, $prime_pow, $exp_d_mpz) = map { Rmpz_init() } 1 .. 6;
    my ($cand_q, $cand_n, $cand_n_minus_1, $pow2_minus_1)     = map { Rmpz_init() } 1 .. 4;
    my ($first_q, $step_q, $high_q, $low_q)                   = map { Rmpz_init() } 1 .. 4;
    my ($child_m, $child_lcm)                                 = map { Rmpz_init() } 1 .. 2;

    my sub record_solution ($cand) {
        return if Rmpz_cmp($cand, $win_low) < 0 || Rmpz_cmp($cand, $upper_bound) > 0;
        if (!defined($best_solution) || Rmpz_cmp($cand, $best_solution) < 0) {
            $best_solution = Rmpz_init_set($cand);
            Rmpz_sub_ui($upper_bound, $best_solution, 1);
        }
    }

    my sub mpz_is_prime ($z) {
        return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
    }

    # Lazily extend the global cache of eligible primes up to $cap_uv / $cap_mpz.
    my sub ensure_elig_prime ($idx, $cap_uv = undef, $cap_mpz = undef) {
        return 1 if $idx <= $#ELIG_PRIMES;

        while ($#ELIG_PRIMES < $idx) {
            if (!defined $elig_scanned_mpz) {
                my $np = next_prime($elig_scanned_uv);
                if (!ref($np) && $np <= ULONG_MAX) {
                    return 0 if defined($cap_uv) && $np > $cap_uv;
                    if (defined $cap_mpz) {
                        Rmpz_set_ui($tmp, $np);
                        return 0 if Rmpz_cmp($tmp, $cap_mpz) > 0;
                    }
                    $elig_scanned_uv = $np;

                    my $order_uv = znorder(2, $np);
                    my $pm1_uv   = $np - 1;
                    my $l0_uv    = ($order_uv & 1) ? (2 * $order_uv) : $order_uv;
                    next if ($l0_uv % $pm1_uv) == 0;

                    push @ELIG_PRIMES, $np;
                    push @ELIG_ORDERS, Rmpz_init_set_ui($order_uv);
                    push @ELIG_PM1,    $pm1_uv;
                }
                else {
                    return 0 if defined($cap_uv);
                    Rmpz_set_str($tmp, "$np", 10);
                    return 0 if defined($cap_mpz) && Rmpz_cmp($tmp, $cap_mpz) > 0;
                    $elig_scanned_mpz = Rmpz_init_set($tmp);

                    my $p_str     = Rmpz_get_str($elig_scanned_mpz, 10);
                    my $order_str = Math::Prime::Util::GMP::znorder('2', $p_str);
                    my $order_mpz = Rmpz_init_set_str($order_str, 10);
                    my $pm1_mpz   = Rmpz_init();
                    Rmpz_sub_ui($pm1_mpz, $elig_scanned_mpz, 1);

                    Rmpz_set($tmp2, $order_mpz);
                    Rmpz_mul_2exp($tmp2, $tmp2, 1) if Rmpz_tstbit($tmp2, 0);
                    next                           if Rmpz_divisible_p($tmp2, $pm1_mpz);

                    push @ELIG_PRIMES, Rmpz_init_set($elig_scanned_mpz);
                    push @ELIG_ORDERS, $order_mpz;
                    push @ELIG_PM1,    $pm1_mpz;
                }
            }
            else {
                return 0 if defined($cap_uv);
                my $next_str = Math::Prime::Util::GMP::next_prime(Rmpz_get_str($elig_scanned_mpz, 10));
                Rmpz_set_str($tmp, $next_str, 10);
                return 0 if defined($cap_mpz) && Rmpz_cmp($tmp, $cap_mpz) > 0;
                Rmpz_set($elig_scanned_mpz, $tmp);

                my $order_str = Math::Prime::Util::GMP::znorder('2', $next_str);
                my $order_mpz = Rmpz_init_set_str($order_str, 10);
                my $pm1_mpz   = Rmpz_init();
                Rmpz_sub_ui($pm1_mpz, $elig_scanned_mpz, 1);

                Rmpz_set($tmp2, $order_mpz);
                Rmpz_mul_2exp($tmp2, $tmp2, 1) if Rmpz_tstbit($tmp2, 0);
                next                           if Rmpz_divisible_p($tmp2, $pm1_mpz);

                push @ELIG_PRIMES, Rmpz_init_set($elig_scanned_mpz);
                push @ELIG_ORDERS, $order_mpz;
                push @ELIG_PM1,    $pm1_mpz;
            }
        }
        return 1;
    }

    # Extend Wieferich cache only if search ceiling ever requires w > 2^64.
    my sub extend_wieferich_cache ($limit_mpz) {
        return
             if !defined($wief_scanned_mpz)
          && Rmpz_fits_ulong_p($limit_mpz)
          && Rmpz_get_ui($limit_mpz) <= $wief_scanned_uv;
        if (!defined $wief_scanned_mpz) {
            return if Rmpz_sizeinbase($limit_mpz, 2) <= 64;
            $wief_scanned_mpz = Rmpz_init_set_str('18446744073709551615', 10);
        }
        while (1) {
            my $next_str = Math::Prime::Util::GMP::next_prime(Rmpz_get_str($wief_scanned_mpz, 10));
            Rmpz_set_str($tmp, $next_str, 10);
            last if Rmpz_cmp($tmp, $limit_mpz) > 0;
            Rmpz_set($wief_scanned_mpz, $tmp);

            Rmpz_mul($prime_pow, $wief_scanned_mpz, $wief_scanned_mpz);
            Rmpz_sub_ui($tmp, $wief_scanned_mpz, 1);
            Rmpz_powm($rem_mpz, $TWO, $tmp, $prime_pow);
            if (Rmpz_cmp_ui($rem_mpz, 1) == 0) {
                my $order_str = Math::Prime::Util::GMP::znorder('2', $next_str);
                my $order_mpz = Rmpz_init_set_str($order_str, 10);
                my $pm1_mpz   = Rmpz_init();
                Rmpz_sub_ui($pm1_mpz, $wief_scanned_mpz, 1);

                Rmpz_set($tmp2, $order_mpz);
                Rmpz_mul_2exp($tmp2, $tmp2, 1) if Rmpz_tstbit($tmp2, 0);
                next                           if Rmpz_divisible_p($tmp2, $pm1_mpz);

                Rmpz_set($prime_pow, $wief_scanned_mpz);
                my $exp = 1;
                while (1) {
                    Rmpz_mul($prime_pow, $prime_pow, $wief_scanned_mpz);
                    Rmpz_powm($rem_mpz, $TWO, $order_mpz, $prime_pow);
                    last if Rmpz_cmp_ui($rem_mpz, 1) != 0;
                    ++$exp;
                }
                push @WIEFERICH_PRIMES, [Rmpz_init_set($wief_scanned_mpz), $exp, $order_mpz, $pm1_mpz]
                  if $exp > 1;
            }
        }
    }

    ensure_elig_prime($num_factors - 1);
    my @min_elig_primorial = (Rmpz_init_set_ui(1));
    for my $j (1 .. $num_factors) {
        my $prod = Rmpz_init();
        my $pj   = $ELIG_PRIMES[$j - 1];
        if (!ref($pj)) {
            Rmpz_mul_ui($prod, $min_elig_primorial[$j - 1], $pj);
        }
        else {
            Rmpz_mul($prod, $min_elig_primorial[$j - 1], $pj);
        }
        push @min_elig_primorial, $prod;
    }

    Rmpz_set($win_low, $min_elig_primorial[$num_factors]);

    my $win_high = Rmpz_init();
    if (defined $seed_ub) {
        $best_solution = ref($seed_ub) ? Rmpz_init_set($seed_ub) : Rmpz_init_set_str("$seed_ub", 10);
        Rmpz_sub_ui($upper_bound, $best_solution, 1);
        Rmpz_set($win_high, $upper_bound);
    }
    else {
        Rmpz_mul_ui($win_high, $win_low, 64);
        Rmpz_set_ui($win_high, 10_000) if Rmpz_cmp_ui($win_high, 10_000) < 0;
    }

    # Scan candidates q = start_q + j*step_q <= max_q for the smallest prime q
    # not dividing $wief_part such that 2^(mult - 1) == 1 (mod q) and
    # (r - 1) does not divide (mult*q - 1) for every prime r | mult*q.
    my sub scan_terminal_progression ($mult, $start_q, $step_q, $max_q, $wief_part, $has_wief_part, $m_pm1_ref) {
        Rmpz_sub($tmp2, $max_q, $start_q);
        Rmpz_fdiv_q($tmp2, $tmp2, $step_q);
        my $num_steps = Rmpz_fits_ulong_p($tmp2) ? Rmpz_get_ui($tmp2) + 1 : ULONG_MAX;

        Rmpz_sub_ui($exp_d_mpz, $mult, 1);    # D = mult - 1

        # Pre-filter active forbidden residue classes q == mult^(-1) (mod r - 1) for r | mult.
        my @bad_congs;
        for my $rm1 (@$m_pm1_ref) {
            if (!ref($rm1)) {
                next if Rmpz_gcd_ui($tmp, $mult, $rm1) != 1;
                my $m_mod  = Rmpz_fdiv_ui($mult, $rm1);
                my $bad_r  = invmod($m_mod, $rm1);
                my $s_mod  = Rmpz_fdiv_ui($start_q, $rm1);
                my $st_mod = Rmpz_fdiv_ui($step_q,  $rm1);
                my $g      = gcd($st_mod, $rm1);
                next if (($bad_r - $s_mod) % $g) != 0;
                push @bad_congs, [$rm1, $bad_r];
            }
            else {
                Rmpz_gcd($tmp, $mult, $rm1);
                next if Rmpz_cmp_ui($tmp, 1) != 0;
                Rmpz_invert($tmp2, $mult, $rm1);
                push @bad_congs, [Rmpz_init_set($rm1), Rmpz_init_set($tmp2)];
            }
        }

        # Algebraic shortcut: when many steps remain and D = mult - 1 <= 224 bits,
        # factor 2^D - 1 directly because 2^(mult*q - 1) == 1 (mod q) <=> q | 2^D - 1.
        if ($num_steps >= 16 && Rmpz_sizeinbase($exp_d_mpz, 2) <= 22) {
            my $exp_d = Rmpz_get_ui($exp_d_mpz);
            if ($num_steps > 24 + $exp_d / 16 && $exp_d <= 224) {
                Rmpz_ui_pow_ui($pow2_minus_1, 2, $exp_d);
                Rmpz_sub_ui($pow2_minus_1, $pow2_minus_1, 1);

                return if Rmpz_cmp_ui($pow2_minus_1, 1) == 0;

                my %seen;
                my @factors = sort { length($a) <=> length($b) || $a cmp $b }
                  grep { !$seen{$_}++ } Math::Prime::Util::GMP::factor(Rmpz_get_str($pow2_minus_1, 10));

                foreach my $factor_str (@factors) {
                    Rmpz_set_str($cand_q, $factor_str, 10);
                    next if Rmpz_cmp($cand_q, $start_q) < 0;
                    last if Rmpz_cmp($cand_q, $max_q) > 0;
                    Rmpz_sub($tmp3, $cand_q, $start_q);
                    next if !Rmpz_divisible_p($tmp3, $step_q);
                    next if $has_wief_part && Rmpz_divisible_p($wief_part, $cand_q);

                    if (Rmpz_cmp($cand_q, $mult) <= 0) {
                        Rmpz_sub_ui($tmp, $cand_q, 1);
                        next if Rmpz_divisible_p($exp_d_mpz, $tmp);
                    }

                    my $bad = 0;
                    for my $bc (@bad_congs) {
                        if (!ref($bc->[0])) {
                            if (Rmpz_fdiv_ui($cand_q, $bc->[0]) == $bc->[1]) {
                                $bad = 1;
                                last;
                            }
                        }
                        else {
                            Rmpz_fdiv_r($tmp, $cand_q, $bc->[0]);
                            if (Rmpz_cmp($tmp, $bc->[1]) == 0) {
                                $bad = 1;
                                last;
                            }
                        }
                    }
                    next if $bad;

                    Rmpz_mul($cand_n, $mult, $cand_q);
                    record_solution($cand_n);
                    return;
                }
                return;
            }
        }

        # Native UV loop when max_q and step_q fit in unsigned long.
        if (Rmpz_fits_ulong_p($max_q) && Rmpz_fits_ulong_p($step_q)) {
            my ($q_uv, $max_uv, $step_uv) = (Rmpz_get_ui($start_q), Rmpz_get_ui($max_q), Rmpz_get_ui($step_q));

            for (; $q_uv <= $max_uv ; $q_uv += $step_uv) {
                next if $q_uv > $SMALL_PRIMORIAL_MAX_P && gcd($q_uv, $SMALL_PRIMORIAL_UV) != 1;

                my $bad = 0;
                for my $bc (@bad_congs) {
                    if (!ref($bc->[0])) {
                        if (($q_uv % $bc->[0]) == $bc->[1]) {
                            $bad = 1;
                            last;
                        }
                    }
                }
                next if $bad;

                # Test primality BEFORE expensive 90+-bit exponentiation 2^(mult - 1) mod q.
                next if !is_prime($q_uv);

                Rmpz_set_ui($cand_q, $q_uv);
                if (Rmpz_cmp($cand_q, $mult) <= 0) {
                    Rmpz_set_ui($tmp, $q_uv - 1);
                    next if Rmpz_divisible_p($exp_d_mpz, $tmp);
                }

                Rmpz_powm($rem_mpz, $TWO, $exp_d_mpz, $cand_q);
                next if Rmpz_cmp_ui($rem_mpz, 1) != 0;
                next if $has_wief_part && Rmpz_divisible_ui_p($wief_part, $q_uv);

                Rmpz_mul_ui($cand_n, $mult, $q_uv);
                record_solution($cand_n);
                return;
            }
            return;
        }

        # Arbitrary-precision GMP loop: filter via small-prime GCD, forbidden congruences,
        # and C-GMP Miller-Rabin (zero string allocation) before big-exponent powm.
        Rmpz_set($cand_q, $start_q);
        for (; Rmpz_cmp($cand_q, $max_q) <= 0 ; Rmpz_add($cand_q, $cand_q, $step_q)) {
            next
              if Rmpz_cmp_ui($cand_q, $SMALL_PRIMORIAL_MAX_P) > 0
              && Rmpz_gcd_ui($tmp, $cand_q, $SMALL_PRIMORIAL_UV) != 1;

            my $bad = 0;
            for my $bc (@bad_congs) {
                if (!ref($bc->[0])) {
                    if (Rmpz_fdiv_ui($cand_q, $bc->[0]) == $bc->[1]) {
                        $bad = 1;
                        last;
                    }
                }
                else {
                    Rmpz_fdiv_r($tmp, $cand_q, $bc->[0]);
                    if (Rmpz_cmp($tmp, $bc->[1]) == 0) {
                        $bad = 1;
                        last;
                    }
                }
            }
            next if $bad;

            next if Rmpz_probab_prime_p($cand_q, 1) == 0;

            if (Rmpz_cmp($cand_q, $mult) <= 0) {
                Rmpz_sub_ui($tmp, $cand_q, 1);
                next if Rmpz_divisible_p($exp_d_mpz, $tmp);
            }

            Rmpz_powm($rem_mpz, $TWO, $exp_d_mpz, $cand_q);
            next if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            next if !mpz_is_prime($cand_q);
            next if $has_wief_part && Rmpz_divisible_p($wief_part, $cand_q);

            Rmpz_mul($cand_n, $mult, $cand_q);
            record_solution($cand_n);
            return;
        }
    }

    # Search all valid candidates cand = wief_part * q in [floor_bound, upper_bound].
    my sub search_with_wieferich_base ($floor_bound, $wief_part, $wief_lcm, $num_wief_factors, $wief_pm1_ref) {
        my $rem_factors = $num_factors - $num_wief_factors;
        return if $rem_factors < 0 || Rmpz_cmp($wief_part, $upper_bound) > 0;

        Rmpz_gcd($tmp, $wief_part, $wief_lcm);
        return if Rmpz_cmp_ui($tmp, 1) != 0;

        if ($rem_factors == 0) {
            Rmpz_sub_ui($cand_n_minus_1, $wief_part, 1);
            for my $rm1 (@$wief_pm1_ref) {
                if (!ref($rm1)) {
                    return if Rmpz_divisible_ui_p($cand_n_minus_1, $rm1);
                }
                else {
                    return if Rmpz_divisible_p($cand_n_minus_1, $rm1);
                }
            }
            record_solution($wief_part);
            return;
        }

        my $has_wief_part = (Rmpz_cmp_ui($wief_part, 1) > 0) ? 1 : 0;

        # Single remaining prime factor q: cand = wief_part * q.
        if ($rem_factors == 1) {
            my ($qmax, $qmin, $ceil_q) = ($tmp, $tmp2, $tmp3);

            Rmpz_fdiv_q($qmax, $upper_bound, $wief_part);
            Rmpz_set_ui($qmin, 17);
            if (Rmpz_cmp($floor_bound, $wief_part) > 0) {
                Rmpz_cdiv_q($ceil_q, $floor_bound, $wief_part);
                Rmpz_set($qmin, $ceil_q) if Rmpz_cmp($ceil_q, $qmin) > 0;
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            Rmpz_invert($first_q, $wief_part, $wief_lcm) or return;
            Rmpz_set($step_q, $wief_lcm);

            if (Rmpz_cmp($first_q, $qmin) < 0) {
                Rmpz_sub($tmp3, $qmin, $first_q);
                Rmpz_cdiv_q($tmp3, $tmp3, $step_q);
                Rmpz_addmul($first_q, $tmp3, $step_q);
            }
            return if Rmpz_cmp($first_q, $qmax) > 0;

            scan_terminal_progression($wief_part, $first_q, $step_q, $qmax, $wief_part, $has_wief_part, $wief_pm1_ref);
            return;
        }

        # Build prefix products using the smallest eligible primes.
        my @prefix_prod = (Rmpz_init_set($wief_part));
        for my $j (1 .. $rem_factors) {
            Rmpz_fdiv_q($tmp, $upper_bound, $prefix_prod[$j - 1]);
            my $ok =
                Rmpz_fits_ulong_p($tmp)
              ? ensure_elig_prime($j - 1, Rmpz_get_ui($tmp), undef)
              : ensure_elig_prime($j - 1, undef,             $tmp);
            return if !$ok;

            my $prod = Rmpz_init();
            my $pj   = $ELIG_PRIMES[$j - 1];
            if (!ref($pj)) {
                Rmpz_mul_ui($prod, $prefix_prod[$j - 1], $pj);
            }
            else {
                Rmpz_mul($prod, $prefix_prod[$j - 1], $pj);
            }
            return if Rmpz_cmp($prod, $upper_bound) > 0;
            push @prefix_prod, $prod;
        }

        my $effective_floor = Rmpz_init_set($floor_bound);
        my $floor_active    = (Rmpz_cmp($effective_floor, $prefix_prod[$rem_factors]) > 0) ? 1 : 0;
        Rmpz_set($effective_floor, $prefix_prod[$rem_factors]) if !$floor_active;

        my $max_prime_allowed = Rmpz_init_set_ui(17);
        for my $depth (0 .. $rem_factors - 2) {
            Rmpz_fdiv_q($tmp, $upper_bound, $prefix_prod[$depth]);
            Rmpz_root($tmp, $tmp, $rem_factors - $depth);
            Rmpz_set($max_prime_allowed, $tmp) if Rmpz_cmp($tmp, $max_prime_allowed) > 0;
        }
        my $max_prime_uv = Rmpz_fits_ulong_p($max_prime_allowed) ? Rmpz_get_ui($max_prime_allowed) : undef;

        my @partial_m   = map { Rmpz_init() } 0 .. $rem_factors;
        my @partial_lcm = map { Rmpz_init() } 0 .. $rem_factors;
        my @depth_qmax  = map { Rmpz_init() } 0 .. $rem_factors;
        my @depth_qmin  = map { Rmpz_init() } 0 .. $rem_factors;
        my @depth_ceil  = map { Rmpz_init() } 0 .. $rem_factors;
        Rmpz_set($partial_m[0],   $wief_part);
        Rmpz_set($partial_lcm[0], $wief_lcm);

        my @chosen_pm1 = (@$wief_pm1_ref);
        my $min_k_mpz  = Rmpz_init();

        my $search_subtree = sub ($depth, $start_idx, $factors_left) {
            my $m    = $partial_m[$depth];
            my $L    = $partial_lcm[$depth];
            my $qmax = $depth_qmax[$depth];
            my $qmin = $depth_qmin[$depth];
            my $ceil = $depth_ceil[$depth];

            Rmpz_fdiv_q($qmax, $upper_bound, $m);

            Rmpz_root($tmp, $qmax, $factors_left);
            my $hi_mpz = Rmpz_init_set($tmp);
            my $hi_uv  = Rmpz_fits_ulong_p($hi_mpz) ? Rmpz_get_ui($hi_mpz) : undef;

            return if !ensure_elig_prime($start_idx, $hi_uv, $hi_mpz);
            my $lo = $ELIG_PRIMES[$start_idx];
            return if (!ref($lo) ? (defined($hi_uv) && $lo > $hi_uv) : (Rmpz_cmp($lo, $hi_mpz) > 0));

            # Lower bound on cofactor q from product of the next factors_left eligible primes.
            if (!ref($lo)) {
                Rmpz_set_ui($qmin, $lo);
            }
            else {
                Rmpz_set($qmin, $lo);
            }
            for my $offset (1 .. $factors_left - 1) {
                my $idx = $start_idx + $offset;
                if (ensure_elig_prime($idx, $max_prime_uv, $max_prime_allowed)) {
                    my $pk = $ELIG_PRIMES[$idx];
                    if (!ref($pk)) {
                        Rmpz_mul_ui($qmin, $qmin, $pk);
                    }
                    else {
                        Rmpz_mul($qmin, $qmin, $pk);
                    }
                }
                else {
                    Rmpz_add_ui($tmp, $max_prime_allowed, 1);
                    Rmpz_mul($qmin, $qmin, $tmp);
                }
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }

            if ($floor_active) {
                Rmpz_cdiv_q($ceil, $effective_floor, $m);
                if (Rmpz_cmp($ceil, $qmin) > 0) {
                    Rmpz_set($qmin, $ceil);
                    return if Rmpz_cmp($qmin, $qmax) > 0;
                }
            }

            # Modular lower-bound lift: q >= (m^(-1) mod L).
            if (Rmpz_cmp_ui($L, 2) > 0) {
                Rmpz_invert($first_q, $m, $L) or return;
                if (Rmpz_cmp($first_q, $qmin) < 0) {
                    Rmpz_sub($tmp, $qmin, $first_q);
                    Rmpz_cdiv_q($tmp, $tmp, $L);
                    Rmpz_addmul($first_q, $tmp, $L);
                }
                return if Rmpz_cmp($first_q, $qmax) > 0;
            }

            # Standard recursive branching when more than two primes remain.
            if ($factors_left > 2) {
                my $next_m   = $partial_m[$depth + 1];
                my $next_lcm = $partial_lcm[$depth + 1];

                for (my $i = $start_idx ; ; ++$i) {
                    last if !ensure_elig_prime($i, $hi_uv, $hi_mpz);
                    my $p = $ELIG_PRIMES[$i];
                    last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_mpz) > 0));

                    if (!ref($p)) {
                        next if $has_wief_part && Rmpz_divisible_ui_p($wief_part, $p);
                        next if Rmpz_divisible_ui_p($L, $p);
                    }
                    else {
                        next if $has_wief_part && Rmpz_divisible_p($wief_part, $p);
                        next if Rmpz_divisible_p($L, $p);
                    }

                    my $z_mpz = $ELIG_ORDERS[$i];
                    Rmpz_gcd($tmp, $m, $z_mpz);
                    next if Rmpz_cmp_ui($tmp, 1) != 0;

                    Rmpz_lcm($next_lcm, $L, $z_mpz);
                    next if Rmpz_cmp($next_lcm, $upper_bound) >= 0;

                    # Non-Carmichael invariant: no chosen prime r may satisfy (r - 1) | next_lcm.
                    my $pm1 = $ELIG_PM1[$i];
                    if (!ref($pm1)) {
                        next if Rmpz_divisible_ui_p($next_lcm, $pm1);
                    }
                    else {
                        next if Rmpz_divisible_p($next_lcm, $pm1);
                    }

                    if (Rmpz_cmp($next_lcm, $L) != 0) {
                        my $ok = 1;
                        for my $rm1 (@chosen_pm1) {
                            if (!ref($rm1)) {
                                if (Rmpz_divisible_ui_p($next_lcm, $rm1)) {
                                    $ok = 0;
                                    last;
                                }
                            }
                            else {
                                if (Rmpz_divisible_p($next_lcm, $rm1)) {
                                    $ok = 0;
                                    last;
                                }
                            }
                        }
                        next if !$ok;
                    }

                    if (!ref($p)) {
                        Rmpz_mul_ui($next_m, $m, $p);
                    }
                    else {
                        Rmpz_mul($next_m, $m, $p);
                    }

                    # Exact first-congruence pruning: lift minimal reachable product k_min
                    # to k_first >= k_min with k_first == 1 (mod next_lcm); prune if > upper_bound.
                    Rmpz_fdiv_q($tmp, $upper_bound, $next_m);
                    next if !ensure_elig_prime($i + $factors_left - 1, Rmpz_fits_ulong_p($tmp) ? Rmpz_get_ui($tmp) : undef, $tmp);

                    Rmpz_set($min_k_mpz, $next_m);
                    my $exceeded = 0;
                    for my $off (1 .. $factors_left - 1) {
                        my $pk = $ELIG_PRIMES[$i + $off];
                        if (!ref($pk)) {
                            Rmpz_mul_ui($min_k_mpz, $min_k_mpz, $pk);
                        }
                        else {
                            Rmpz_mul($min_k_mpz, $min_k_mpz, $pk);
                        }
                        if (Rmpz_cmp($min_k_mpz, $upper_bound) > 0) {
                            $exceeded = 1;
                            last;
                        }
                    }
                    next if $exceeded;

                    Rmpz_sub_ui($tmp, $min_k_mpz, 1);
                    Rmpz_fdiv_r($tmp2, $tmp, $next_lcm);
                    if (Rmpz_cmp_ui($tmp2, 0) != 0) {
                        Rmpz_sub($tmp, $next_lcm, $tmp2);
                        Rmpz_add($min_k_mpz, $min_k_mpz, $tmp);
                        next if Rmpz_cmp($min_k_mpz, $upper_bound) > 0;
                    }

                    push @chosen_pm1, $pm1;
                    __SUB__->($depth + 1, $i + 1, $factors_left - 1);
                    pop @chosen_pm1;

                    if (defined $best_solution) {
                        Rmpz_fdiv_q($qmax, $upper_bound, $m);
                        Rmpz_root($hi_mpz, $qmax, $factors_left);
                        $hi_uv = Rmpz_fits_ulong_p($hi_mpz) ? Rmpz_get_ui($hi_mpz) : undef;
                        last
                          if (
                              !ref($p)
                              ? (defined($hi_uv) && $p >= $hi_uv)
                              : (Rmpz_cmp($p, $hi_mpz) >= 0)
                             );
                    }
                }
                return;
            }

            # Specialized tail (factors_left == 2): iterate over p and scan arithmetic progression for q > p.
            for (my $i = $start_idx ; ; ++$i) {
                last if !ensure_elig_prime($i, $hi_uv, $hi_mpz);
                my $p = $ELIG_PRIMES[$i];
                last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_mpz) > 0));

                if (!ref($p)) {
                    next if $has_wief_part && Rmpz_divisible_ui_p($wief_part, $p);
                    next if Rmpz_divisible_ui_p($L, $p);
                }
                else {
                    next if $has_wief_part && Rmpz_divisible_p($wief_part, $p);
                    next if Rmpz_divisible_p($L, $p);
                }

                my $z_mpz = $ELIG_ORDERS[$i];
                Rmpz_gcd($tmp, $m, $z_mpz);
                next if Rmpz_cmp_ui($tmp, 1) != 0;

                Rmpz_lcm($child_lcm, $L, $z_mpz);

                my $pm1 = $ELIG_PM1[$i];
                if (!ref($pm1)) {
                    next if Rmpz_divisible_ui_p($child_lcm, $pm1);
                }
                else {
                    next if Rmpz_divisible_p($child_lcm, $pm1);
                }

                if (Rmpz_cmp($child_lcm, $L) != 0) {
                    my $ok = 1;
                    for my $rm1 (@chosen_pm1) {
                        if (!ref($rm1)) {
                            if (Rmpz_divisible_ui_p($child_lcm, $rm1)) {
                                $ok = 0;
                                last;
                            }
                        }
                        else {
                            if (Rmpz_divisible_p($child_lcm, $rm1)) {
                                $ok = 0;
                                last;
                            }
                        }
                    }
                    next if !$ok;
                }

                if (!ref($p)) {
                    Rmpz_mul_ui($child_m, $m, $p);
                    Rmpz_fdiv_q_ui($high_q, $qmax, $p);
                    Rmpz_set_ui($low_q, $p + 1);
                }
                else {
                    Rmpz_mul($child_m, $m, $p);
                    Rmpz_fdiv_q($high_q, $qmax, $p);
                    Rmpz_add_ui($low_q, $p, 1);
                }

                Rmpz_invert($first_q, $child_m, $child_lcm) or next;
                next if Rmpz_cmp($first_q, $high_q) > 0;

                Rmpz_set($step_q, $child_lcm);

                if ($floor_active) {
                    if (!ref($p)) {
                        Rmpz_cdiv_q_ui($tmp2, $ceil, $p);
                    }
                    else {
                        Rmpz_cdiv_q($tmp2, $ceil, $p);
                    }
                    Rmpz_set($low_q, $tmp2) if Rmpz_cmp($tmp2, $low_q) > 0;
                }

                if (Rmpz_cmp($first_q, $low_q) < 0) {
                    Rmpz_sub($tmp2, $low_q, $first_q);
                    Rmpz_cdiv_q($tmp2, $tmp2, $step_q);
                    Rmpz_addmul($first_q, $tmp2, $step_q);
                }
                next if Rmpz_cmp($first_q, $high_q) > 0;

                push @chosen_pm1, $pm1;
                scan_terminal_progression($child_m, $first_q, $step_q, $high_q, $wief_part, $has_wief_part, \@chosen_pm1);
                pop @chosen_pm1;

                if (defined $best_solution) {
                    Rmpz_fdiv_q($qmax, $upper_bound, $m);
                    Rmpz_root($hi_mpz, $qmax, 2);
                    $hi_uv = Rmpz_fits_ulong_p($hi_mpz) ? Rmpz_get_ui($hi_mpz) : undef;
                    last
                      if (
                          !ref($p)
                          ? (defined($hi_uv) && $p >= $hi_uv)
                          : (Rmpz_cmp($p, $hi_mpz) >= 0)
                         );
                }
            }
        };

        $search_subtree->(0, 0, $rem_factors);
    }

    # ---- Main Search Driver ------------------------------------------------------

    my $one        = Rmpz_init_set_ui(1);
    my $two        = Rmpz_init_set_ui(2);
    my $wief_limit = Rmpz_init();

    while (1) {
        last if Rmpz_cmp($win_low, $win_high) > 0;
        Rmpz_set($upper_bound, $win_high);

        Rmpz_fdiv_q($wief_limit, $upper_bound, $min_elig_primorial[$num_factors - 1]);
        Rmpz_sqrt($wief_limit, $wief_limit);
        extend_wieferich_cache($wief_limit);

        # Case 1: Squarefree candidates (r = 0 Wieferich prime powers), initialized with L_0 = 2.
        search_with_wieferich_base($win_low, $one, $two, 0, []);

        # Case 2: Candidates divisible by valid Wieferich prime powers w^e (e >= 2).
        my @wief_combos = ([$one, $two, 0, []]);
        foreach my $w (@WIEFERICH_PRIMES) {
            my ($prime, $max_exp, $order_mpz, $pm1) = @$w;
            my @extended;
            foreach my $combo (@wief_combos) {
                my ($base_m, $base_lcm, $num_wief, $pm1_ref) = @$combo;
                next if $num_wief + 1 > $num_factors;
                for my $exp (2 .. $max_exp) {
                    my $next_m = Rmpz_init();
                    if (!ref($prime)) {
                        Rmpz_ui_pow_ui($next_m, $prime, $exp);
                    }
                    else {
                        Rmpz_pow_ui($next_m, $prime, $exp);
                    }
                    Rmpz_mul($next_m, $next_m, $base_m);
                    last if Rmpz_cmp($next_m, $upper_bound) > 0;

                    my $next_lcm = Rmpz_init();
                    Rmpz_lcm($next_lcm, $order_mpz, $base_lcm);

                    if (!ref($pm1)) {
                        next if Rmpz_divisible_ui_p($next_lcm, $pm1);
                    }
                    else {
                        next if Rmpz_divisible_p($next_lcm, $pm1);
                    }
                    my $ok = 1;
                    for my $rm1 (@$pm1_ref) {
                        if (!ref($rm1)) {
                            if (Rmpz_divisible_ui_p($next_lcm, $rm1)) {
                                $ok = 0;
                                last;
                            }
                        }
                        else {
                            if (Rmpz_divisible_p($next_lcm, $rm1)) {
                                $ok = 0;
                                last;
                            }
                        }
                    }
                    next if !$ok;

                    push @extended, [$next_m, $next_lcm, $num_wief + 1, [@$pm1_ref, $pm1]];
                }
            }
            push @wief_combos, @extended;
        }

        shift @wief_combos;    # Skip r = 0 already searched above.
        foreach my $combo (@wief_combos) {
            search_with_wieferich_base($win_low, @$combo);
        }

        last if defined $best_solution;

        Rmpz_add_ui($win_low, $win_high, 1);
        Rmpz_mul_ui($win_high, $win_high, 8);
    }

    return $best_solution;
}

$| = 1;
my $max_n       = 15;
my $seed_bounds = build_small_L_bounds($max_n);

for my $n (2 .. $max_n) {
    my $ans = smallest_non_carmichael_psp2($n, $seed_bounds->{$n});
    say "$n $ans";
}
