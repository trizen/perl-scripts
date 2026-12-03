#!/usr/bin/env perl

# Generalized from Daniel Suteu's OEIS A328935 search script
# Enumerates all imprimitive Carmichael numbers with k >= 3 distinct prime factors in [A, B].
#
# Requires Math::Prime::Util >= 0.74 and Math::GMPz.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

sub imprimitive_carmichaels_in_range ($A, $B, $k) {

    die "k must be an integer >= 3\n" if !defined($k) || "$k" !~ /\A\d+\z/ || $k < 3;
    $k = 0 + $k;

    my sub to_mpz ($val) {
        return Rmpz_init_set($val) if ref($val) eq 'Math::GMPz';
        die "Bounds A and B must be non-negative integers\n"
          if !defined($val) || "$val" !~ /\A\d+\z/;
        return Rmpz_init_set_str("$val", 10);
    }

    my $min_n_global = to_mpz($A);
    my $bound        = to_mpz($B);

    Rmpz_set_ui($min_n_global, 1) if Rmpz_cmp_ui($min_n_global, 1) < 0;
    return [] if Rmpz_cmp($bound, $min_n_global) < 0 || Rmpz_cmp_ui($bound, 561) < 0;

    my $FORCE_BITS  = 64;
    my $FORCE_COUNT = 16;
    my $FORCE_RATIO = 0.75;
    my $STEP_DIV    = 64;

    # ---- search state -------------------------------------------------------

    my $NULL = $Math::GMPz::NULL;
    my @results;

    # Cache of primes p == 1 (mod g) with g + 1 <= p <= g^2 - g + 1 for even g >= 4.
    my %class_primes_cache;

    # Reusable GMPz temporaries (never live across recursive calls)
    my ($tmp,      $tmp2,   $cand_q,  $step_q, $n_minus_1, $cand_n) = map { Rmpz_init() } 1 .. 6;
    my ($tail_lcm, $tail_m, $tail_m1, $q_hi,   $q_lo,      $prog_q) = map { Rmpz_init() } 1 .. 6;
    my ($g_sq, $cand_lcm, $cand_gsq, $force_qmax) = map { Rmpz_init() } 1 .. 4;

    # ---- helpers ------------------------------------------------------------

    # Approximate log(z) from the top 15 decimal digits (accurate to ~1e-14).
    my sub mpz_log ($z) {
        my $s   = Rmpz_get_str($z, 10);
        my $len = length($s);
        return log($s) if $len <= 15;
        return log(substr($s, 0, 15)) + ($len - 15) * log(10);
    }

    my $log_bound = mpz_log($bound);

    my sub record_candidate ($n) {
        return if Rmpz_cmp($n, $min_n_global) < 0 || Rmpz_cmp($n, $bound) > 0;
        push @results, Rmpz_init_set($n);
    }

    # Geometric lower bound prod_{i=1}^k (i * g + 1) on any k-prime product in class C_g,
    # since the i-th smallest element of {1 + a*g : a >= 1} is at least i*g + 1.
    my sub class_geom_lower ($dst, $g) {
        Rmpz_set_ui($dst, 1);
        Rmpz_mul_ui($dst, $dst, $_ * $g + 1) for 1 .. $k;
    }

    # All primes p == 1 (mod g) with g + 1 <= p <= g^2 - g + 1.
    # Because (p - 1) | lambda(m) < g^2 and g | (p - 1), p - 1 is a positive multiple
    # of g strictly below g^2, so p - 1 <= g*(g - 1) = g^2 - g.
    my sub get_class_primes ($g) {
        return $class_primes_cache{$g} if exists $class_primes_cache{$g};

        # Only g - 1 integers 1 + a*g (1 <= a <= g - 1) exist in [g + 1, g^2 - g + 1],
        # so C_g cannot contain k distinct primes unless g - 1 >= k.
        return ($class_primes_cache{$g} = []) if $g - 1 < $k;

        my $max_p = $g * ($g - 1) + 1;
        die "Class parameter g=$g exceeds native integer range\n" if $max_p < 0 || $max_p > ~0;

        my @cp;
        for (my $p = $g + 1 ; $p <= $max_p ; $p += $g) {
            push @cp, $p if is_prime($p);
        }

        return ($class_primes_cache{$g} = \@cp);
    }

    # Products prefix[j] of the j smallest primes in class C_g (0 <= j <= k).
    # Returns undef if fewer than k primes exist or if prefix[k] > $bound.
    my sub class_prefix ($g) {
        my $cp = get_class_primes($g);
        return if @$cp < $k;

        my @prefix = (Rmpz_init_set_ui(1));
        for my $j (0 .. $k - 1) {
            my $z = Rmpz_init();
            Rmpz_mul_ui($z, $prefix[$j], $cp->[$j]);
            return if Rmpz_cmp($z, $bound) > 0;
            push @prefix, $z;
        }

        return \@prefix;
    }

    # ---- search inside class C_g for m = p_1 * ... * p_k in [$min_n_global, $bound] ----

    my sub search_class ($g, $prefix) {
        my $cp = get_class_primes($g);
        return if @$cp < $k;

        my $max_p = $g * ($g - 1) + 1;
        Rmpz_ui_pow_ui($g_sq, $g, 2);

        my $sieve_max    = $cp->[-1];
        my @primes       = (@$cp, $sieve_max + 1);    # trailing sentinel > $sieve_max
        my $num_primes   = scalar(@primes);
        my $sentinel     = $sieve_max + 1;
        my $log_sentinel = log($sentinel);

        # Prefix sums of log(primes[j]) for O(1) telescoping lower bounds on products.
        my @cum_log = (0);
        push @cum_log, $cum_log[-1] + log($_) for @primes;

        my $min_n         = Rmpz_init_set($min_n_global);
        my $min_n_matters = (Rmpz_cmp($min_n, $prefix->[$k]) > 0) ? 1 : 0;
        Rmpz_set($min_n, $prefix->[$k]) if !$min_n_matters;

        # Per-depth state
        my @M  = map { Rmpz_init() } 0 .. $k;    # partial product m = p_1 * ... * p_d
        my @LL = map { Rmpz_init() } 0 .. $k;    # L_d = lcm(p_1 - 1, ..., p_d - 1)
        my @GG = (0) x ($k + 1);                 # G_d = gcd(p_1 - 1, ..., p_d - 1)
        my @QM = map { Rmpz_init() } 0 .. $k;    # floor(bound / m)
        my @QN = map { Rmpz_init() } 0 .. $k;    # lower bound on remaining cofactor q
        my @AQ = map { Rmpz_init() } 0 .. $k;    # ceil(min_n / m)
        Rmpz_set_ui($M[0],  1);
        Rmpz_set_ui($LL[0], 1);

        my $search = sub ($depth, $i0, $rem, $log_m) {
            my $m    = $M[$depth];
            my $L    = $LL[$depth];
            my $G    = $GG[$depth];
            my $qmax = $QM[$depth];
            my $qmin = $QN[$depth];
            my $aq   = $AQ[$depth];

            Rmpz_fdiv_q($qmax, $bound, $m);

            # Loop bound: p^rem <= qmax and p <= sieve_max.
            Rmpz_root($tmp, $qmax, $rem);
            my $hi = Rmpz_cmp_ui($tmp, $sieve_max) > 0 ? $sieve_max : Rmpz_get_ui($tmp);

            my $lo = $primes[$i0];
            return if $lo > $hi;

            # Lower bound on cofactor q from the next $rem primes compatible with m and L:
            # any prime r | m dividing (p - 1) would divide both N and N - 1, impossible;
            # and lcm(L, p - 1) | lambda(N) < g^2 is required for imprimitivity.
            Rmpz_set_ui($qmin, 1);
            {
                my ($idx, $got) = ($i0, 0);
                while ($got < $rem) {
                    my $p = $primes[$idx++];
                    last if $p > $sieve_max;
                    my $pm1 = $p - 1;
                    next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;
                    Rmpz_lcm_ui($tmp, $L, $pm1);
                    next if Rmpz_cmp($tmp, $g_sq) >= 0;
                    Rmpz_mul_ui($qmin, $qmin, $p);
                    ++$got;
                }
                return if $got < $rem;
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            if ($min_n_matters) {
                Rmpz_cdiv_q($aq, $min_n, $m);
                if (Rmpz_cmp($aq, $qmin) > 0) {
                    Rmpz_set($qmin, $aq);
                    return if Rmpz_cmp($qmin, $qmax) > 0;
                }
            }

            # ---- forced completion ------------------------------------------
            # By Korselt's criterion, L | (m * q - 1), so q lies in the arithmetic
            # progression q == m^(-1) (mod L). When few candidates remain in
            # [qmin, min(qmax, sieve_max^rem)], factor and check all of them directly.
            if (Rmpz_cmp_ui($L, 1) > 0) {
                Rmpz_ui_pow_ui($force_qmax, $sieve_max, $rem);
                Rmpz_set($force_qmax, $qmax) if Rmpz_cmp($qmax, $force_qmax) < 0;

                if (Rmpz_cmp($qmin, $force_qmax) <= 0 && Rmpz_invert($cand_q, $m, $L)) {
                    if (Rmpz_cmp($cand_q, $qmin) < 0) {
                        Rmpz_sub($tmp, $qmin, $cand_q);
                        Rmpz_cdiv_q($tmp, $tmp, $L);
                        Rmpz_addmul($cand_q, $tmp, $L);
                    }

                    return if Rmpz_cmp($cand_q, $force_qmax) > 0;

                    Rmpz_sub($tmp, $force_qmax, $cand_q);
                    Rmpz_fdiv_q($tmp, $tmp, $L);

                    if (Rmpz_fits_ulong_p($tmp) && Rmpz_sizeinbase($force_qmax, 2) <= $FORCE_BITS) {
                        my $cnt = Rmpz_get_ui($tmp) + 1;

                        my $thr = $FORCE_COUNT;
                        if ($FORCE_RATIO > 0) {
                            my $n_est = $hi > $lo ? ($hi / log($hi) - $lo / log($lo > 2 ? $lo : 3)) : 1;
                            $n_est = 1 if $n_est < 1;
                            my $by_cost = $FORCE_RATIO * $n_est;
                            $thr = $by_cost if $by_cost > $thr;
                        }

                        if ($cnt <= $thr) {
                            Rmpz_set($step_q, $cand_q);

                            while (Rmpz_cmp($step_q, $force_qmax) <= 0) {
                                my $qs = Rmpz_fits_ulong_p($step_q) ? Rmpz_get_ui($step_q) : Rmpz_get_str($step_q, 10);

                                if (is_rough($qs, $lo) && is_almost_prime($rem, $qs)) {
                                    my @factors = factor_exp($qs);
                                    if (@factors == $rem && $factors[0][0] >= $lo) {
                                        my $ok    = 1;
                                        my $cur_g = $G;
                                        Rmpz_set($cand_lcm, $L);
                                        Rmpz_mul($cand_n, $m, $step_q);
                                        Rmpz_sub_ui($n_minus_1, $cand_n, 1);

                                        for my $pe (@factors) {
                                            my ($s, $e) = @$pe;
                                            my $sm1 = $s - 1;
                                            if ($e != 1 || $s > $max_p || $sm1 % $g != 0) {
                                                $ok = 0;
                                                last;
                                            }
                                            Rmpz_set_ui($tmp2, $sm1);
                                            if (!Rmpz_divisible_p($n_minus_1, $tmp2)) {
                                                $ok = 0;
                                                last;
                                            }
                                            $cur_g = gcd($cur_g, $sm1);
                                            Rmpz_lcm_ui($cand_lcm, $cand_lcm, $sm1);
                                        }

                                        if ($ok && $cur_g == $g && Rmpz_cmp($g_sq, $cand_lcm) > 0) {
                                            record_candidate($cand_n);
                                        }
                                    }
                                }
                                Rmpz_add($step_q, $step_q, $L);
                            }
                            return;
                        }
                    }
                }
            }

            # ---- ordinary recursion ($rem > 2) ------------------------------
            if ($rem > 2) {
                my $child_m   = $M[$depth + 1];
                my $child_lcm = $LL[$depth + 1];

                for (my $i = $i0 ; ; ++$i) {
                    my $p = $primes[$i];
                    last if $p > $hi;

                    # Telescoping log lower bound: since primes in C_g are increasing,
                    # m * p * (next rem - 1 primes) >= m * prod_{j=i}^{i+rem-1} primes[j].
                    my $end_idx = $i + $rem;
                    my $min_rem_log =
                        $end_idx <= $num_primes
                      ? $cum_log[$end_idx] - $cum_log[$i]
                      : $cum_log[$num_primes] - $cum_log[$i] + ($end_idx - $num_primes) * $log_sentinel;
                    last if $log_m + $min_rem_log > $log_bound + 1e-9;

                    my $pm1 = $p - 1;
                    next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

                    # Prefix invariants: g = g(N) | G_{d+1} and L_{d+1} | lambda(N) < g^2.
                    Rmpz_lcm_ui($child_lcm, $L, $pm1);
                    next if Rmpz_cmp($child_lcm, $g_sq) >= 0;
                    next if Rmpz_cmp($child_lcm, $bound) >= 0;

                    my $child_g = ($depth == 0) ? $pm1 : gcd($G, $pm1);
                    Rmpz_ui_pow_ui($cand_gsq, $child_g, 2);
                    next if Rmpz_cmp($cand_gsq, $child_lcm) <= 0;

                    $GG[$depth + 1] = $child_g;
                    Rmpz_mul_ui($child_m, $m, $p);
                    __SUB__->($depth + 1, $i + 1, $rem - 1, $log_m + log($p));
                }
                return;
            }

            # ---- tail ($rem == 2): choose p = p_{k-1} and terminal prime q = p_k ----
            for (my $i = $i0 ; ; ++$i) {
                my $p = $primes[$i];
                last if $p > $hi;

                {
                    my $end_idx = $i + 2;
                    my $min_rem_log =
                        $end_idx <= $num_primes
                      ? $cum_log[$end_idx] - $cum_log[$i]
                      : $cum_log[$num_primes] - $cum_log[$i] + ($end_idx - $num_primes) * $log_sentinel;
                    last if $log_m + $min_rem_log > $log_bound + 1e-9;
                }

                my $pm1 = $p - 1;
                Rmpz_lcm_ui($tail_lcm, $L, $pm1);
                next if Rmpz_cmp($tail_lcm, $g_sq) >= 0;

                my $tail_g = gcd($G, $pm1);
                Rmpz_ui_pow_ui($cand_gsq, $tail_g, 2);
                next if Rmpz_cmp($cand_gsq, $tail_lcm) <= 0;

                Rmpz_mul_ui($tail_m, $m, $p);

                # M2^(-1) mod L2 exists iff gcd(m, p - 1) = 1.
                Rmpz_invert($prog_q, $tail_m, $tail_lcm) or next;

                Rmpz_fdiv_q_ui($q_hi, $qmax, $p);
                Rmpz_set_ui($q_hi, $max_p) if Rmpz_cmp_ui($q_hi, $max_p) > 0;
                next                       if Rmpz_cmp($prog_q, $q_hi) > 0;

                Rmpz_sub_ui($tail_m1, $tail_m, 1);

                # Single candidate in [1, q_hi]: test divisibility (q - 1) | (M2 - 1) first.
                Rmpz_add($tmp2, $prog_q, $tail_lcm);
                if (Rmpz_cmp($tmp2, $q_hi) > 0) {
                    next if Rmpz_cmp_ui($prog_q, $p + 2) < 0;
                    Rmpz_sub_ui($tmp2, $prog_q, 1);
                    next if !Rmpz_divisible_p($tail_m1, $tmp2);
                    Rmpz_mul($cand_n, $tail_m, $prog_q);
                    next if Rmpz_cmp($cand_n, $min_n) < 0;

                    my $qm1 = Rmpz_get_ui($tmp2);    # fits: prog_q <= q_hi <= max_p
                    next if gcd($tail_g, $qm1) != $g;
                    Rmpz_lcm_ui($cand_lcm, $tail_lcm, $qm1);

                    if (   Rmpz_cmp($g_sq, $cand_lcm) > 0
                        && is_prime(Rmpz_fits_ulong_p($prog_q) ? Rmpz_get_ui($prog_q) : Rmpz_get_str($prog_q, 10))) {
                        record_candidate($cand_n);
                    }
                }
                else {
                    # Multiple candidates: (q - 1) is a proper divisor of M2 - 1, so q <= (M2 + 1) / 2.
                    Rmpz_add_ui($tmp2, $tail_m, 1);
                    Rmpz_fdiv_q_2exp($tmp2, $tmp2, 1);
                    Rmpz_set($q_hi, $tmp2) if Rmpz_cmp($tmp2, $q_hi) < 0;

                    Rmpz_set_ui($q_lo, $p + 2);
                    if ($min_n_matters) {
                        Rmpz_cdiv_q_ui($tmp2, $aq, $p);
                        Rmpz_set($q_lo, $tmp2) if Rmpz_cmp($tmp2, $q_lo) > 0;
                    }

                    if (Rmpz_cmp($prog_q, $q_lo) < 0) {
                        Rmpz_sub($tmp2, $q_lo, $prog_q);
                        Rmpz_cdiv_q($tmp2, $tmp2, $tail_lcm);
                        Rmpz_addmul($prog_q, $tmp2, $tail_lcm);
                    }
                    next if Rmpz_cmp($prog_q, $q_hi) > 0;

                    Rmpz_sub($tmp2, $q_hi, $prog_q);
                    Rmpz_fdiv_q($tmp2, $tmp2, $tail_lcm);

                    my $native = Rmpz_fits_ulong_p($tail_m1) && Rmpz_fits_ulong_p($q_hi) && Rmpz_fits_ulong_p($tail_lcm);

                    # Many steps: enumerate all divisors of M2 - 1 in [q_lo - 1, q_hi - 1].
                    if ($native && $STEP_DIV > 0 && Rmpz_fits_ulong_p($tmp2) && Rmpz_get_ui($tmp2) >= $STEP_DIV) {
                        my $hn = Rmpz_get_ui($q_hi);
                        my $tn = Rmpz_get_ui($prog_q);
                        my $ln = Rmpz_get_ui($tail_lcm);

                        foreach my $dv (divisors(Rmpz_get_ui($tail_m1), $hn - 1)) {
                            my $qn = $dv + 1;
                            next if $qn < $tn;
                            last if $qn > $hn;
                            if (($qn - $tn) % $ln == 0 && gcd($tail_g, $dv) == $g) {
                                Rmpz_lcm_ui($cand_lcm, $tail_lcm, $dv);
                                if (Rmpz_cmp($g_sq, $cand_lcm) > 0 && is_prime($qn)) {
                                    Rmpz_mul_ui($cand_n, $tail_m, $qn);
                                    record_candidate($cand_n);
                                }
                            }
                        }
                    }
                    elsif ($native) {
                        my ($tn, $hn, $ln, $mn) = (Rmpz_get_ui($prog_q), Rmpz_get_ui($q_hi), Rmpz_get_ui($tail_lcm), Rmpz_get_ui($tail_m1));
                        for (; $tn <= $hn ; $tn += $ln) {
                            my $dv = $tn - 1;
                            if ($mn % $dv == 0 && gcd($tail_g, $dv) == $g) {
                                Rmpz_lcm_ui($cand_lcm, $tail_lcm, $dv);
                                if (Rmpz_cmp($g_sq, $cand_lcm) > 0 && is_prime($tn)) {
                                    Rmpz_mul_ui($cand_n, $tail_m, $tn);
                                    record_candidate($cand_n);
                                }
                            }
                        }
                    }
                    else {
                        while (Rmpz_cmp($prog_q, $q_hi) <= 0) {
                            Rmpz_sub_ui($tmp2, $prog_q, 1);
                            if (Rmpz_divisible_p($tail_m1, $tmp2)) {
                                my $dv = Rmpz_get_ui($tmp2);    # fits: prog_q <= q_hi <= max_p
                                if (gcd($tail_g, $dv) == $g) {
                                    Rmpz_lcm_ui($cand_lcm, $tail_lcm, $dv);
                                    if (   Rmpz_cmp($g_sq, $cand_lcm) > 0
                                        && is_prime(Rmpz_fits_ulong_p($prog_q) ? Rmpz_get_ui($prog_q) : Rmpz_get_str($prog_q, 10))) {
                                        Rmpz_mul($cand_n, $tail_m, $prog_q);
                                        record_candidate($cand_n);
                                    }
                                }
                            }
                            Rmpz_add($prog_q, $prog_q, $tail_lcm);
                        }
                    }
                }
            }
        };

        $search->(0, 0, $k, 0.0);
    }

    # ---- search all active classes C_g over [$min_n_global, $bound] ---------

    # g >= 4 is even and g - 1 >= k (at least k primes in [g + 1, g^2 - g + 1]).
    my $g_start = $k + 1;
    $g_start += 1 if $g_start & 1;
    $g_start = 4  if $g_start < 4;

    for (my $g = $g_start ; ; $g += 2) {
        class_geom_lower($tmp, $g);
        last if Rmpz_cmp($tmp, $bound) > 0;

        my $pref = class_prefix($g) or next;
        search_class($g, $pref);
    }

    @results = sort { Rmpz_cmp($a, $b) } @results;
    return \@results;
}

# Example: all imprimitive Carmichael numbers with k = 3 prime factors up to 10^8
my $terms = imprimitive_carmichaels_in_range(1, '100000000', 3);
say for @$terms;

