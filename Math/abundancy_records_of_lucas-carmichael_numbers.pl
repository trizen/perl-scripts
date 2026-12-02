#!/usr/bin/env perl

# Daniel Suteu (with assistance from Claude AI and Google Gemini)
# 02 December 2026

# Lucas-Carmichael numbers (OEIS A006972) whose abundancy index sigma(n)/n exceeds that of all
# smaller Lucas-Carmichael numbers.
#
# Requires Math::GMPz, Math::Prime::Util >= 0.74 and Math::Prime::Util::GMP.
#
# How the search works
# --------------------
#   * By definition, a composite integer n = p_1 * ... * p_k (k >= 3) is a Lucas-Carmichael
#     number iff it is squarefree and (p_i + 1) | (n + 1) for every prime p_i | n (which
#     forces n to be odd). At depth d with partial product m = p_1 * ... * p_d and
#     L = lcm(p_1 + 1, ..., p_d + 1), any completion n = m * Q <= B must satisfy
#     m * Q == -1 (mod L), so Q == -m^(-1) (mod L).
#   * Abundancy index pruning:  For m * Q <= B with all prime factors of Q >= min_p,
#     log(sigma(m * Q)/(m * Q)) is bounded above by summing log(1 + 1/q) over the smallest
#     allowed primes >= min_p whose logarithms sum to at most log(B/m).  Since n is squarefree
#     and (r + 1) | (n + 1) for any prime r | m, no prime factor q | Q can satisfy
#     q == -1 (mod r) (otherwise r | (q + 1) | (n + 1), contradicting r | n).  Primes with
#     q == -1 (mod r) are excluded for every r in {3, 5, 7, 11, 13} dividing m.  Beyond the
#     cached table (TABLE_MAX), a rigorous analytic bound is used.
#   * Monotone binary search cutoff:  For p > 13, the child m * p inherits the same congruence
#     table, so viability under the abundancy bound is monotonically non-increasing in p; the
#     largest viable p is found once per node via binary search.
#   * Dead-child prefiltering:  Most candidate children p have least valid cofactor
#     Q' == -(m * p)^(-1) (mod lcm(L, p + 1)) larger than B / (m * p).  Whenever m * p,
#     L * (p + 1), ceil(A/m), and floor(B/m) fit in 60 bits, this is checked in native machine
#     integers before touching GMP.
#   * Early coprimality test:  gcd(m, p + 1) = 1 is checked first, skipping per-child setup
#     for the ~70% of primes that fail it.
#   * Direct cofactor factoring:  When only one candidate Q' exists in a child subtree, or when
#     few candidates remain in the arithmetic progression Q == -m^(-1) (mod L) and B/m fits in
#     FORCE_BITS, candidates are factored directly rather than branching further.
#   * Final single prime q > max_p:  When one prime factor suffices (r_min = 1), (q + 1) | (m - 1)
#     and q satisfies an explicit upper bound from sigma(m)*(q + 1)/(m * q) > Tn/Td.  Depending
#     on the number of steps, we either iterate over even divisors of (m - 1) or walk the
#     arithmetic progression q == -m^(-1) (mod L).

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz             qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);
use Math::Prime::Util::GMP ();

use constant {
              LOG2        => log(2),
              PRIME_CHUNK => 1 << 16,
              FORCE_BITS  => 128,
              FORCE_COUNT => 16,
              FORCE_RATIO => 0.3,
              STEP_DIV    => 64,
              TABLE_MAX   => 300_000,
             };

# Maximum value accepted by GMP's *_ui functions (2^32 - 1 on 32-bit GMP / Windows, 2^64 - 1 on 64-bit GMP)
my $ULONG_MAX = do {
    my $z = Rmpz_init_set_str('4294967295', 10);
    Rmpz_add_ui($z, $z, 1);
    Rmpz_fits_ulong_p($z) ? ~0 : 4294967295;
};
my $MAX_UI_PRIME = $ULONG_MAX - 1000;

sub lucas_carmichael_abundancy_records ($max_limit, $callback) {

    # -----------------------------------------------------------------------
    # Search state & reusable GMP scratch buffers
    # -----------------------------------------------------------------------

    my $NULL = $Math::GMPz::NULL;

    my $upper_bound = Rmpz_init();    # current inclusive upper bound B; lowered on every find
    my $log_bound   = 0.0;            # natural logarithm of B
    my $bound_gen   = 0;              # incremented whenever B is lowered
    my $best_n      = Rmpz_init();
    my $best_sigma  = Rmpz_init();
    my $found_best  = 0;

    # Threshold sigma(n)/n > Tn/Td
    my ($THRESH_NUM, $THRESH_DEN) = (Rmpz_init(), Rmpz_init());
    my $log_thresh = 0.0;

    # Small primes r for which p == -1 (mod r) exclusions are precomputed
    my @SMALL_PRIMES = (3, 5, 7, 11, 13);
    my %PRIME_BIT    = (3 => 1, 5 => 2, 7 => 4, 11 => 8, 13 => 16);

    # Scratch values (never live across a recursive call)
    my ($tmp,       $tmp2,    $tmp3,    $tmp4,        $first_q, $cur_q, $n_plus_1,     $m_minus_1, $cand_n, $cand_sigma) = map { Rmpz_init() } 1 .. 10;
    my ($child_lcm, $child_m, $child_q, $child_max_q, $lower_q, $max_q, $min_q_from_a, $root_q,    $base_q)              = map { Rmpz_init() } 1 .. 9;

    my @PREFIX_M     = map { Rmpz_init() } 0 .. 100;    # m = p_1 * ... * p_d at depth d
    my @PREFIX_SIGMA = map { Rmpz_init() } 0 .. 100;    # sigma(m)
    my @PREFIX_LCM   = map { Rmpz_init() } 0 .. 100;    # lcm(p_1 + 1, ..., p_d + 1)

    # Cumulative abundancy tables indexed by bitmask of @SMALL_PRIMES dividing m:
    #   TABLE_PRIMES[mask]    = odd primes p with p != -1 (mod r) for all r in mask
    #   TABLE_CUM_LOG_P[mask] = prefix sums of log(p), starting with 0.0
    #   TABLE_CUM_GAIN[mask]  = prefix sums of log(1 + 1/p), starting with 0.0
    #   TABLE_NEXT_P[mask]    = next integer to sieve up to TABLE_MAX
    my (@TABLE_PRIMES, @TABLE_CUM_LOG_P, @TABLE_CUM_GAIN, @TABLE_NEXT_P);

    # -----------------------------------------------------------------------
    # Auxiliary functions
    # -----------------------------------------------------------------------

    my sub mpz_to_uv ($z) {
        return Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : 0 + Rmpz_get_str($z, 10);
    }

    my sub mpz_log ($z) {
        my ($mantissa, $exp2) = Rmpz_get_d_2exp($z);
        return $mantissa > 0 ? log($mantissa) + $exp2 * LOG2 : 0.0;
    }

    my sub set_bound ($z) {
        Rmpz_set($upper_bound, $z);
        $log_bound = mpz_log($upper_bound);
        ++$bound_gen;
    }

    my sub set_threshold ($num_str, $den_str) {
        Rmpz_set_str($THRESH_NUM, $num_str, 10);
        Rmpz_set_str($THRESH_DEN, $den_str, 10);
        $log_thresh = mpz_log($THRESH_NUM) - mpz_log($THRESH_DEN);
    }

    my sub record_solution ($n, $sigma) {
        Rmpz_set($best_n,     $n);
        Rmpz_set($best_sigma, $sigma);
        $found_best = 1;
        Rmpz_sub_ui($tmp, $n, 1);    # strictly smaller numbers only from now on
        set_bound($tmp);
    }

    my sub z_is_prime ($z) {
        return Rmpz_fits_ulong_p($z)
          ? is_prime(Rmpz_get_ui($z))
          : Math::Prime::Util::GMP::is_prime(Rmpz_get_str($z, 10));
    }

    # Exact check: sigma(n)/n > Tn/Td  <=>  sigma(n) * Td > Tn * n
    my sub exceeds_threshold ($n, $sigma) {
        Rmpz_mul($tmp2, $sigma, $THRESH_DEN);
        Rmpz_mul($tmp3, $n,     $THRESH_NUM);
        return Rmpz_cmp($tmp2, $tmp3) > 0;
    }

    my sub extend_abundancy_table ($mask, $upto) {

        if (!$TABLE_PRIMES[$mask]) {
            $TABLE_PRIMES[$mask]    = [];
            $TABLE_CUM_LOG_P[$mask] = [0.0];
            $TABLE_CUM_GAIN[$mask]  = [0.0];
            $TABLE_NEXT_P[$mask]    = 3;
        }

        $upto = TABLE_MAX if $upto > TABLE_MAX;
        my $start = $TABLE_NEXT_P[$mask];
        return if $start > $upto;

        my @excluded_moduli = grep { $mask & $PRIME_BIT{$_} } @SMALL_PRIMES;
        my ($primes, $cum_log_p, $cum_gain) = ($TABLE_PRIMES[$mask], $TABLE_CUM_LOG_P[$mask], $TABLE_CUM_GAIN[$mask]);
        my ($sum_log_p, $sum_gain) = ($cum_log_p->[-1], $cum_gain->[-1]);

      PRIME: foreach my $p (@{primes($start, $upto)}) {
            for my $r (@excluded_moduli) { next PRIME if $p % $r == $r - 1 }
            $sum_log_p += log($p);
            $sum_gain  += log(1 + 1 / $p);
            push @$primes,    $p;
            push @$cum_log_p, $sum_log_p;
            push @$cum_gain,  $sum_gain;
        }

        $TABLE_NEXT_P[$mask] = $upto + 1;
    }

    # Count of elements in sorted array $arr strictly less than $x
    my sub lower_bound_index ($arr, $x) {
        my ($lo, $hi) = (0, scalar(@$arr));
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            if   ($arr->[$mid] < $x) { $lo = $mid + 1 }
            else                     { $hi = $mid }
        }
        return $lo;
    }

    # Rigorous upper bound for sum log(1 + 1/q) over distinct allowed primes q >= x
    # whose logarithms sum to at most $log_budget.
    #
    # Math note: Since log(1 + 1/t) / log(t) is strictly decreasing for t > 1, any prime
    # q >= x_tail beyond the cached table contributes at most log(1 + 1/x_tail) per unit
    # of log(x_tail), so at most floor(rem_budget / log(x_tail)) such primes can fit.
    my sub max_abundancy_gain ($mask, $x, $log_budget) {

        return 0.0 if $log_budget <= 0.0;

        extend_abundancy_table($mask, 3) if !$TABLE_PRIMES[$mask];

        my $primes    = $TABLE_PRIMES[$mask];
        my $cum_log_p = $TABLE_CUM_LOG_P[$mask];
        my $cum_gain  = $TABLE_CUM_GAIN[$mask];
        my $idx0      = lower_bound_index($primes, $x);

        while ($TABLE_NEXT_P[$mask] <= TABLE_MAX && ($idx0 >= @$primes || $cum_log_p->[-1] - $cum_log_p->[$idx0] <= $log_budget)) {
            extend_abundancy_table($mask, 2 * $TABLE_NEXT_P[$mask]);
            $idx0 = lower_bound_index($primes, $x);
        }

        my $count = scalar(@$primes);

        # x lies beyond the precomputed table: use pure analytic bound
        if ($idx0 >= $count) {
            my $x_tail = ($x > $TABLE_NEXT_P[$mask]) ? $x : $TABLE_NEXT_P[$mask];
            return int($log_budget / log($x_tail)) * log(1 + 1 / $x_tail);
        }

        my $base_log_p = $cum_log_p->[$idx0];

        # All cached primes >= x fit in the budget: add analytic tail for primes >= x_tail
        if ($cum_log_p->[$count] - $base_log_p <= $log_budget) {
            my $x_tail = $TABLE_NEXT_P[$mask];
            my $k      = int(($log_budget - ($cum_log_p->[$count] - $base_log_p)) / log($x_tail));
            return $cum_gain->[$count] - $cum_gain->[$idx0] + $k * log(1 + 1 / $x_tail);
        }

        # Binary search for the largest prefix of cached primes >= x fitting in $log_budget
        my ($lo, $hi) = ($idx0, $count);
        while ($lo < $hi) {
            my $mid = ($lo + $hi + 1) >> 1;
            if   ($cum_log_p->[$mid] - $base_log_p <= $log_budget) { $lo = $mid }
            else                                                   { $hi = $mid - 1 }
        }

        return $cum_gain->[$lo] - $cum_gain->[$idx0];
    }

    # Minimum number of allowed primes >= $x needed to raise log(sigma(m)/m) = $log_abund
    # above $log_thresh. Returns ($min_rem_primes, $is_feasible), where $is_feasible is 0
    # if even the cheapest such primes exceed $log_budget = log(B/m).
    my sub min_primes_needed ($mask, $x, $log_abund, $log_budget, $min_factors) {

        my $needed_gain = $log_thresh - $log_abund - 1e-12;
        return ($min_factors, 1) if $needed_gain <= 0.0;

        extend_abundancy_table($mask, 3) if !$TABLE_PRIMES[$mask];

        my $primes    = $TABLE_PRIMES[$mask];
        my $cum_log_p = $TABLE_CUM_LOG_P[$mask];
        my $cum_gain  = $TABLE_CUM_GAIN[$mask];
        my $idx0      = lower_bound_index($primes, $x);

        while ($TABLE_NEXT_P[$mask] <= TABLE_MAX && ($idx0 >= @$primes || $cum_gain->[-1] - $cum_gain->[$idx0] <= $needed_gain)) {
            last if $idx0 < @$primes && $cum_log_p->[-1] - $cum_log_p->[$idx0] > $log_budget + 1e-12;
            extend_abundancy_table($mask, 2 * $TABLE_NEXT_P[$mask]);
            $idx0 = lower_bound_index($primes, $x);
        }

        my $count = scalar(@$primes);
        my $r;

        if ($idx0 < $count && $cum_gain->[$count] - $cum_gain->[$idx0] > $needed_gain) {
            my ($lo, $hi) = (1, $count - $idx0);
            while ($lo < $hi) {
                my $mid = ($lo + $hi) >> 1;
                if   ($cum_gain->[$idx0 + $mid] - $cum_gain->[$idx0] > $needed_gain) { $hi = $mid }
                else                                                                 { $lo = $mid + 1 }
            }
            $r = $lo;
        }
        else {
            # Cached primes alone do not suffice: each remaining prime >= x_tail adds <= log(1 + 1/x_tail)
            my $cached_cnt  = ($idx0 < $count)                              ? $count - $idx0                           : 0;
            my $cached_gain = ($idx0 < $count)                              ? $cum_gain->[$count] - $cum_gain->[$idx0] : 0.0;
            my $x_tail      = ($idx0 < $count || $x < $TABLE_NEXT_P[$mask]) ? $TABLE_NEXT_P[$mask]                     : $x;
            $r = $cached_cnt + int(($needed_gain - $cached_gain) / log(1 + 1 / $x_tail)) + 1;
        }

        $r = $min_factors if $r < $min_factors;

        # Minimum possible logarithmic cost sum(log p) of $r allowed primes >= x
        my $min_cost;
        if ($idx0 + $r <= $count) {
            $min_cost = $cum_log_p->[$idx0 + $r] - $cum_log_p->[$idx0];
        }
        else {
            my $cached_cnt = ($idx0 < $count)                              ? $count - $idx0                             : 0;
            my $cached_log = ($idx0 < $count)                              ? $cum_log_p->[$count] - $cum_log_p->[$idx0] : 0.0;
            my $x_tail     = ($idx0 < $count || $x < $TABLE_NEXT_P[$mask]) ? $TABLE_NEXT_P[$mask]                       : $x;
            $min_cost = $cached_log + ($r - $cached_cnt) * log($x_tail);
        }

        return ($r, ($min_cost > $log_budget + 1e-12) ? 0 : 1);
    }

    # True if the child m * p (p >= $x, table mask $child_mask) can still reach the threshold.
    # Monotone in x: if it fails for x, it fails for every larger x.
    my sub child_viable ($child_mask, $x, $log_abund, $log_m) {
        my $child_log_abund = $log_abund + log(1 + 1 / $x);
        return 1 if $child_log_abund > $log_thresh + 1e-12;
        my $rem_budget = $log_bound - $log_m - log($x);
        return 0 if $rem_budget < -1e-12;
        return ($child_log_abund + max_abundancy_gain($child_mask, $x + 1, $rem_budget + 1e-12) > $log_thresh - 1e-12) ? 1 : 0;
    }

    # Test whether candidate cofactor Q (all prime factors >= $min_p, at least $min_factors
    # distinct prime factors) yields a valid Lucas-Carmichael number n = m * Q with sigma(n)/n > T.
    # Populates $cand_n and $cand_sigma on success.
    my sub test_cofactor ($m_cur, $sigma_cur, $q_cand, $min_p, $min_factors) {

        if (Rmpz_fits_ulong_p($q_cand)) {
            my $q_ui = Rmpz_get_ui($q_cand);
            return 0 if !is_rough($q_ui, $min_p);

            # Since every prime factor of Q is >= min_p, Q < min_p^2 implies Q is prime,
            # and (Q + 1) | (m * Q + 1) = m*(Q + 1) - (m - 1) reduces to (Q + 1) | (m - 1).
            if ($min_p <= 4294967295 && $q_ui < $min_p * $min_p) {
                return 0 if $min_factors > 1;
                Rmpz_sub_ui($m_minus_1, $m_cur, 1);
                return 0 if !Rmpz_divisible_ui_p($m_minus_1, $q_ui + 1);
                return 0 if !is_prime($q_ui);
                Rmpz_mul_ui($cand_n,     $m_cur,     $q_ui);
                Rmpz_mul_ui($cand_sigma, $sigma_cur, $q_ui + 1);
                return exceeds_threshold($cand_n, $cand_sigma);
            }

            my @factors = factor_exp($q_ui);
            return 0 if @factors < $min_factors;

            Rmpz_mul_ui($cand_n, $m_cur, $q_ui);
            Rmpz_add_ui($n_plus_1, $cand_n, 1);
            Rmpz_set($cand_sigma, $sigma_cur);

            for my $pe (@factors) {
                my ($prime, $exp) = @$pe;
                return 0 if $exp != 1;
                return 0 if !Rmpz_divisible_ui_p($n_plus_1, $prime + 1);
                Rmpz_mul_ui($cand_sigma, $cand_sigma, $prime + 1);
            }

            return exceeds_threshold($cand_n, $cand_sigma);
        }

        my $q_str = Rmpz_get_str($q_cand, 10);
        return 0 if !is_rough($q_str, $min_p);

        my @factors = factor_exp($q_str);
        return 0 if @factors < $min_factors;

        Rmpz_mul($cand_n, $m_cur, $q_cand);
        Rmpz_add_ui($n_plus_1, $cand_n, 1);
        Rmpz_set($cand_sigma, $sigma_cur);

        for my $pe (@factors) {
            my ($prime, $exp) = @$pe;
            return 0 if $exp != 1;
            if (!ref($prime) && length($prime) <= 20 && $prime < $ULONG_MAX) {
                return 0 if !Rmpz_divisible_ui_p($n_plus_1, $prime + 1);
                Rmpz_mul_ui($cand_sigma, $cand_sigma, $prime + 1);
            }
            else {
                Rmpz_set_str($tmp3, "$prime", 10);
                Rmpz_add_ui($tmp3, $tmp3, 1);
                return 0 if !Rmpz_divisible_p($n_plus_1, $tmp3);
                Rmpz_mul($cand_sigma, $cand_sigma, $tmp3);
            }
        }

        return exceeds_threshold($cand_n, $cand_sigma);
    }

    # Branch-and-bound search over n = m * Q in [min_n, upper_bound]
    my sub search_range ($min_n_in) {

        my $min_n = Rmpz_init_set($min_n_in);

        Rmpz_set_ui($PREFIX_M[0],     1);
        Rmpz_set_ui($PREFIX_SIGMA[0], 1);
        Rmpz_set_ui($PREFIX_LCM[0],   1);

        my $search;

        # Expand one child m * p of node (m, sigma, L) at depth $d; cheap non-GMP filters
        # (coprimality, abundancy bound, native dead-child check) have already succeeded.
        my $process_child = sub ($d, $m, $sigma, $lcm, $log_m, $log_abund, $p, $log_p, $log_abund_p, $next_p1, $next_p2, $child_mask) {

            Rmpz_lcm_ui($child_lcm, $lcm, $p + 1);

            # Lucas-Carmichael requires L_2 | (n + 1), hence L_2 - 1 <= n <= B
            Rmpz_sub_ui($tmp, $child_lcm, 1);
            return if Rmpz_cmp($tmp, $upper_bound) > 0;

            Rmpz_mul_ui($child_m, $m, $p);

            # Completions Q' satisfy Q' == -(m * p)^(-1) (mod L_2), with Q' = 1 or Q' > p
            Rmpz_invert($tmp, $child_m, $child_lcm) or return;
            Rmpz_sub($child_q, $child_lcm, $tmp);

            if (Rmpz_cmp_ui($child_q, 1) == 0) {

                # Check Q' = 1 (n = m * p itself) directly
                if ($d + 1 >= 3 && Rmpz_cmp($child_m, $min_n) >= 0) {
                    Rmpz_mul_ui($tmp, $sigma, $p + 1);
                    if (exceeds_threshold($child_m, $tmp)) {
                        record_solution($child_m, $tmp);
                        return;    # B is now child_m - 1, so no Q' > 1 can fit
                    }
                }
            }

            # Lower bound for Q' > 1: at least next_p1 (or next_p1 * next_p2 at d = 0) and ceil(A / (m*p))
            Rmpz_set_ui($lower_q, $next_p1);
            Rmpz_mul_ui($lower_q, $lower_q, $next_p2) if $d == 0;
            Rmpz_cdiv_q($tmp, $min_n, $child_m);
            Rmpz_set($lower_q, $tmp) if Rmpz_cmp($tmp, $lower_q) > 0;

            # Lift child_q in its residue class (mod child_lcm) to the first value >= lower_q
            if (Rmpz_cmp($child_q, $lower_q) < 0) {
                Rmpz_sub($tmp, $lower_q, $child_q);
                Rmpz_cdiv_q($tmp, $tmp, $child_lcm);
                Rmpz_addmul($child_q, $tmp, $child_lcm);
            }

            Rmpz_fdiv_q($child_max_q, $upper_bound, $child_m);
            return if Rmpz_cmp($child_q, $child_max_q) > 0;    # dead child: no completion <= B

            # If child_q + child_lcm > child_max_q, child_q is the UNIQUE candidate Q' in this subtree
            Rmpz_sub($tmp, $child_max_q, $child_q);
            if (Rmpz_cmp($tmp, $child_lcm) < 0 && Rmpz_sizeinbase($child_q, 2) <= FORCE_BITS) {
                Rmpz_mul_ui($tmp3, $sigma, $p + 1);
                my $min_f = ($d + 1 >= 3) ? 1 : (3 - ($d + 1));
                if (test_cofactor($child_m, $tmp3, $child_q, $next_p1, $min_f)) {
                    record_solution($cand_n, $cand_sigma);
                }
                return;
            }

            if ($d + 1 >= scalar(@PREFIX_M)) {
                push @PREFIX_M,     Rmpz_init();
                push @PREFIX_SIGMA, Rmpz_init();
                push @PREFIX_LCM,   Rmpz_init();
            }

            Rmpz_set($PREFIX_LCM[$d + 1], $child_lcm);
            Rmpz_set($PREFIX_M[$d + 1],   $child_m);
            Rmpz_mul_ui($PREFIX_SIGMA[$d + 1], $sigma, $p + 1);

            $search->($d + 1, $next_p1, $log_m + $log_p, $log_abund + $log_abund_p, $child_mask);
            return;
        };

        # Recursive search at depth d: m = PREFIX_M[d], sigma(m) = PREFIX_SIGMA[d], L = PREFIX_LCM[d],
        # next primes >= $min_p, and $mask encoding which primes of @SMALL_PRIMES divide m.
        $search = sub ($d, $min_p, $log_m, $log_abund, $mask) {

            my $m     = $PREFIX_M[$d];
            my $sigma = $PREFIX_SIGMA[$d];
            my $lcm   = $PREFIX_LCM[$d];

            # ---- Check n = m itself ----------------------------------------------
            if ($d >= 3 && Rmpz_cmp($m, $min_n) >= 0) {
                Rmpz_add_ui($tmp, $m, 1);
                if (Rmpz_divisible_p($tmp, $lcm) && exceeds_threshold($m, $sigma)) {
                    record_solution($m, $sigma);
                }
            }

            Rmpz_fdiv_q($max_q, $upper_bound, $m);
            return if Rmpz_cmp_ui($max_q, $min_p) < 0;

            # Minimum number of remaining primes needed to exceed threshold T
            my $min_factors = ($d >= 2) ? 1 : (3 - $d);
            my ($min_rem_primes, $feasible) = min_primes_needed($mask, $min_p, $log_abund, $log_bound - $log_m, $min_factors);
            return if !$feasible;

            # Since Q >= min_p^(min_rem_primes) and Q <= floor(B/m), the smallest remaining prime
            # cannot exceed floor((B/m)^(1 / min_rem_primes)).
            my $max_p;
            if ($min_rem_primes <= 2) {
                Rmpz_sqrt($root_q, $max_q);
                $max_p = Rmpz_fits_ulong_p($root_q) ? Rmpz_get_ui($root_q) : $MAX_UI_PRIME;
            }
            else {
                Rmpz_root($root_q, $max_q, $min_rem_primes);
                $max_p = Rmpz_fits_ulong_p($root_q) ? Rmpz_get_ui($root_q) : $MAX_UI_PRIME;
                return if $max_p < $min_p;
            }
            $max_p = 1 << 60      if $max_p > (1 << 60);
            $max_p = $MAX_UI_PRIME if $max_p > $MAX_UI_PRIME;

            Rmpz_cdiv_q($min_q_from_a, $min_n, $m);    # Q >= ceil(A / m)

            my $has_base_q = 0;
            if (Rmpz_cmp_ui($lcm, 1) > 0) {
                Rmpz_invert($tmp, $m, $lcm) or return;
                Rmpz_sub($base_q, $lcm, $tmp);
                $has_base_q = 1;
            }

            # ---- Forced completion when few candidates remain --------------------
            # Every completion n = m * Q satisfies m * Q == -1 (mod L), so Q = first_q + t * L.
            if ($has_base_q) {

                Rmpz_set($first_q, $base_q);

                # Enforce Q >= max(min_p, ceil(A / m))
                Rmpz_set_ui($lower_q, $min_p);
                Rmpz_set($lower_q, $min_q_from_a) if Rmpz_cmp($min_q_from_a, $lower_q) > 0;

                if (Rmpz_cmp($first_q, $lower_q) < 0) {
                    Rmpz_sub($tmp, $lower_q, $first_q);
                    Rmpz_cdiv_q($tmp, $tmp, $lcm);
                    Rmpz_addmul($first_q, $tmp, $lcm);
                }

                return if Rmpz_cmp($first_q, $max_q) > 0;    # no candidate in [lower_q, max_q]

                if (Rmpz_sizeinbase($max_q, 2) <= FORCE_BITS) {

                    Rmpz_sub($tmp, $max_q, $first_q);
                    Rmpz_fdiv_q($tmp, $tmp, $lcm);

                    if (Rmpz_fits_ulong_p($tmp)) {

                        my $cand_count = Rmpz_get_ui($tmp) + 1;

                        # Threshold scales with pi(max_p) - pi(min_p) ~ max_p/log(max_p) - min_p/log(min_p)
                        my $force_limit = FORCE_COUNT;
                        if (FORCE_RATIO > 0 && $max_p > $min_p) {
                            my $scaled = FORCE_RATIO * ($max_p / log($max_p) - $min_p / log($min_p > 2 ? $min_p : 3));
                            $force_limit = $scaled if $scaled > $force_limit;
                        }

                        if ($cand_count <= $force_limit) {
                            Rmpz_set($cur_q, $first_q);
                            my $min_f = ($d >= 2) ? 1 : (3 - $d);

                            while (Rmpz_cmp($cur_q, $max_q) <= 0) {
                                if (test_cofactor($m, $sigma, $cur_q, $min_p, $min_f)) {
                                    record_solution($cand_n, $cand_sigma);
                                    return;    # candidates are strictly increasing
                                }
                                Rmpz_add($cur_q, $cur_q, $lcm);
                            }

                            return;
                        }
                    }
                }
            }

            # ---- Branch on next prime p <= max_p ---------------------------------
            if ($d + 1 >= scalar(@PREFIX_M)) {
                push @PREFIX_M,     Rmpz_init();
                push @PREFIX_SIGMA, Rmpz_init();
                push @PREFIX_LCM,   Rmpz_init();
            }

            # a) Small primes in @SMALL_PRIMES: each updates the child's congruence mask
            foreach my $p (@SMALL_PRIMES) {
                next if $p < $min_p;
                last if $p > $max_p;

                next if Rmpz_gcd_ui($NULL, $m, $p + 1) != 1;

                my $child_mask = $mask | $PRIME_BIT{$p};
                next if !child_viable($child_mask, $p, $log_abund, $log_m);
                next if $log_bound - $log_m - log($p) < -1e-12;

                my $next_p1 = next_prime($p);
                my $next_p2 = next_prime($next_p1);

                $process_child->($d, $m, $sigma, $lcm, $log_m, $log_abund, $p, log($p), log(1 + 1 / $p), $next_p1, $next_p2, $child_mask);
            }

            # b) Primes p > 13: congruence mask is unchanged, so child_viable is monotone in p
            #    and the largest viable p is found with a single binary search.
            my $from  = ($min_p > 14) ? $min_p : 14;
            my $x_end = $from - 1;

            if ($from <= $max_p && child_viable($mask, $from, $log_abund, $log_m)) {
                my ($lo, $hi) = ($from, $max_p);
                while ($lo < $hi) {
                    my $mid = ($lo + $hi + 1) >> 1;
                    if   (child_viable($mask, $mid, $log_abund, $log_m)) { $lo = $mid }
                    else                                                 { $hi = $mid - 1 }
                }
                $x_end = $lo;
            }

            return if $from > $x_end;

            # Machine-integer prefilter for dead children when m * p, L * (p + 1), ceil(A/m),
            # and (at depth 0) next_p1 * next_p2 all fit in 60 bits.
            my $max_p1_bits = length(sprintf('%b', $x_end + 1));
            my ($use_native, $m_ui, $lcm_ui, $min_q_a_ui, $max_q_ui, $seen_bound_gen) = (0, 0, 0, 0, 0, -1);

            if (   Rmpz_sizeinbase($m, 2) + $max_p1_bits <= 60
                && Rmpz_sizeinbase($lcm,          2) + $max_p1_bits <= 60
                && Rmpz_sizeinbase($min_q_from_a, 2) <= 60
                && ($d > 0 || 2 * $max_p1_bits <= 60)) {
                $use_native = 1;
                $m_ui       = mpz_to_uv($m);
                $lcm_ui     = mpz_to_uv($lcm);
                $min_q_a_ui = mpz_to_uv($min_q_from_a);
            }

            my $is_root = ($d == 0) ? 1 : 0;

            while ($from <= $x_end) {

                my $to = $from + PRIME_CHUNK - 1;
                $to = $x_end if $to > $x_end;

                my $prime_chunk = primes($from, $to);
                my $cnt         = scalar(@$prime_chunk);

                if ($cnt) {

                    my $after_chunk = next_prime($prime_chunk->[-1]);
                    push @$prime_chunk, $after_chunk, next_prime($after_chunk);

                    for my $k (0 .. $cnt - 1) {

                        my $p   = $prime_chunk->[$k];
                        my $pp1 = $p + 1;

                        next if Rmpz_gcd_ui($NULL, $m, $pp1) != 1;

                        my $log_p = log($p);
                        last if $log_bound - $log_m - $log_p < -1e-12;

                        my ($next_p1, $next_p2) = ($prime_chunk->[$k + 1], $prime_chunk->[$k + 2]);

                        if ($use_native) {

                            if ($seen_bound_gen != $bound_gen) {
                                $seen_bound_gen = $bound_gen;
                                Rmpz_fdiv_q($tmp4, $upper_bound, $m);
                                if   (Rmpz_sizeinbase($tmp4, 2) <= 60) { $max_q_ui   = mpz_to_uv($tmp4) }
                                else                                   { $use_native = 0 }
                            }

                            if ($use_native) {

                                my $is_dead = do {
                                    my $child_lcm_ui = lcm($lcm_ui, $pp1);
                                    my $inv_ui       = invmod(($m_ui * $p) % $child_lcm_ui, $child_lcm_ui);
                                    if (!defined($inv_ui)) { 1 }
                                    else {
                                        my $child_q_ui = $child_lcm_ui - $inv_ui;
                                        if ($child_q_ui == 1) { 0 }
                                        else {
                                            my $lower_q_ui   = $is_root ? $next_p1 * $next_p2 : $next_p1;
                                            my $ceil_a_mp_ui = divint($min_q_a_ui + $p - 1, $p);
                                            $lower_q_ui = $ceil_a_mp_ui if $ceil_a_mp_ui > $lower_q_ui;
                                            if ($child_q_ui < $lower_q_ui) {
                                                $child_q_ui += divint($lower_q_ui - $child_q_ui + $child_lcm_ui - 1, $child_lcm_ui) * $child_lcm_ui;
                                            }
                                            ($child_q_ui > divint($max_q_ui, $p)) ? 1 : 0;
                                        }
                                    }
                                };

                                next if $is_dead;
                            }
                        }

                        $process_child->($d, $m, $sigma, $lcm, $log_m, $log_abund, $p, $log_p, log(1 + 1 / $p), $next_p1, $next_p2, $mask);
                    }
                }

                $from = $to + 1;
            }

            # ---- Single primes q > max_p -----------------------------------------
            # Possible only when r_min = 1 and d >= 2 (so n = m * q has >= 3 prime factors).
            if ($has_base_q && $d >= 2 && $min_rem_primes == 1) {

                # Scratch values were overwritten by recursive calls: recompute them
                Rmpz_invert($tmp, $m, $lcm);
                Rmpz_sub($first_q, $lcm, $tmp);
                Rmpz_cdiv_q($min_q_from_a, $min_n, $m);

                # q >= max(max_p + 1, min_p, ceil(A / m))
                Rmpz_set_ui($lower_q, $max_p + 1);
                Rmpz_set_ui($tmp,     $min_p);
                Rmpz_set($lower_q, $tmp)          if Rmpz_cmp($tmp,          $lower_q) > 0;
                Rmpz_set($lower_q, $min_q_from_a) if Rmpz_cmp($min_q_from_a, $lower_q) > 0;

                if (Rmpz_cmp($first_q, $lower_q) < 0) {
                    Rmpz_sub($tmp, $lower_q, $first_q);
                    Rmpz_cdiv_q($tmp, $tmp, $lcm);
                    Rmpz_addmul($first_q, $tmp, $lcm);
                }

                Rmpz_fdiv_q($child_max_q, $upper_bound, $m);    # B may have been lowered

                # Lucas-Carmichael condition: (q + 1) | (m * q + 1) = m*(q + 1) - (m - 1) => (q + 1) | (m - 1).
                # Since q > max_p >= 3 and m is odd, q + 1 is an even divisor of even m - 1,
                # so q + 1 <= m - 1, i.e., q <= m - 2.
                Rmpz_sub_ui($tmp, $m, 2);
                Rmpz_set($child_max_q, $tmp) if Rmpz_cmp($tmp, $child_max_q) < 0;

                # Abundancy bound for n = m * q:
                #   sigma(m) * (q + 1) / (m * q) > Tn / Td
                #   <=> sigma(m) * Td * (q + 1) > Tn * m * q
                #   <=> q * (Tn * m - sigma(m) * Td) < sigma(m) * Td
                # When Tn * m > sigma(m) * Td, q <= floor((sigma(m) * Td - 1) / (Tn * m - sigma(m) * Td)).
                Rmpz_mul($tmp,  $sigma, $THRESH_DEN);
                Rmpz_mul($tmp2, $m,     $THRESH_NUM);
                if (Rmpz_cmp($tmp2, $tmp) > 0) {
                    Rmpz_sub($tmp2, $tmp2, $tmp);
                    Rmpz_sub_ui($tmp, $tmp, 1);
                    Rmpz_fdiv_q($tmp, $tmp, $tmp2);
                    Rmpz_set($child_max_q, $tmp) if Rmpz_cmp($tmp, $child_max_q) < 0;
                }

                return if Rmpz_cmp($first_q, $child_max_q) > 0;

                Rmpz_sub_ui($m_minus_1, $m, 1);    # m - 1

                Rmpz_sub($tmp, $child_max_q, $first_q);
                Rmpz_fdiv_q($tmp, $tmp, $lcm);     # number of arithmetic progression steps - 1

                # Many progression steps: iterate over even divisors d = q + 1 of m - 1 instead
                if (STEP_DIV > 0 && Rmpz_fits_ulong_p($tmp) && Rmpz_get_ui($tmp) >= STEP_DIV) {

                    Rmpz_add_ui($tmp, $child_max_q, 1);    # d <= child_max_q + 1
                    my $fits_ui = Rmpz_fits_ulong_p($tmp) && Rmpz_fits_ulong_p($lcm);

                    if ($fits_ui) {
                        my $max_div       = Rmpz_get_ui($tmp);
                        my $first_div     = Rmpz_get_ui($first_q) + 1;
                        my $lcm_step_ui   = Rmpz_get_ui($lcm);
                        my $m_minus_1_val = Rmpz_fits_ulong_p($m_minus_1) ? Rmpz_get_ui($m_minus_1) : Rmpz_get_str($m_minus_1, 10);

                        foreach my $div (divisors($m_minus_1_val, $max_div)) {
                            next if $div < $first_div;
                            next if $div & 1;
                            next if ($div - $first_div) % $lcm_step_ui != 0;
                            my $q_ui = $div - 1;
                            next if !is_prime($q_ui);
                            Rmpz_mul_ui($cand_n,     $m,     $q_ui);
                            Rmpz_mul_ui($cand_sigma, $sigma, $q_ui + 1);
                            if (exceeds_threshold($cand_n, $cand_sigma)) {
                                record_solution($cand_n, $cand_sigma);
                                last;
                            }
                        }
                    }
                    else {
                        my $max_div       = Rmpz_get_str($tmp, 10);
                        my $m_minus_1_val = Rmpz_fits_ulong_p($m_minus_1) ? Rmpz_get_ui($m_minus_1) : Rmpz_get_str($m_minus_1, 10);

                        foreach my $div (divisors($m_minus_1_val, $max_div)) {
                            next if $div < 4;
                            if (!ref($div) && length($div) <= 20 && $div < $ULONG_MAX) {
                                Rmpz_set_ui($cur_q, $div - 1);
                            }
                            else {
                                Rmpz_set_str($cur_q, "$div", 10);
                                Rmpz_sub_ui($cur_q, $cur_q, 1);
                            }
                            next if Rmpz_cmp($cur_q, $first_q) < 0;
                            last if Rmpz_cmp($cur_q, $child_max_q) > 0;
                            Rmpz_sub($tmp, $cur_q, $first_q);
                            next if !Rmpz_divisible_p($tmp, $lcm);
                            next if !z_is_prime($cur_q);
                            Rmpz_mul($cand_n, $m, $cur_q);
                            Rmpz_add_ui($tmp3, $cur_q, 1);
                            Rmpz_mul($cand_sigma, $sigma, $tmp3);

                            if (exceeds_threshold($cand_n, $cand_sigma)) {
                                record_solution($cand_n, $cand_sigma);
                                last;
                            }
                        }
                    }
                }

                # Few steps: walk arithmetic progression q = first_q + t * L directly
                else {
                    Rmpz_add_ui($tmp, $child_max_q, 1);
                    if (Rmpz_fits_ulong_p($tmp) && Rmpz_fits_ulong_p($lcm)) {
                        my ($q_ui, $max_q_ui, $step_ui) = (Rmpz_get_ui($first_q), Rmpz_get_ui($child_max_q), Rmpz_get_ui($lcm));
                        if (Rmpz_fits_ulong_p($m_minus_1)) {
                            my $m_minus_1_ui = Rmpz_get_ui($m_minus_1);
                            for (; $q_ui <= $max_q_ui ; $q_ui += $step_ui) {
                                if ($m_minus_1_ui % ($q_ui + 1) == 0 && is_prime($q_ui)) {
                                    Rmpz_mul_ui($cand_n,     $m,     $q_ui);
                                    Rmpz_mul_ui($cand_sigma, $sigma, $q_ui + 1);
                                    if (exceeds_threshold($cand_n, $cand_sigma)) {
                                        record_solution($cand_n, $cand_sigma);
                                        last;
                                    }
                                }
                            }
                        }
                        else {
                            for (; $q_ui <= $max_q_ui ; $q_ui += $step_ui) {
                                if (Rmpz_divisible_ui_p($m_minus_1, $q_ui + 1) && is_prime($q_ui)) {
                                    Rmpz_mul_ui($cand_n,     $m,     $q_ui);
                                    Rmpz_mul_ui($cand_sigma, $sigma, $q_ui + 1);
                                    if (exceeds_threshold($cand_n, $cand_sigma)) {
                                        record_solution($cand_n, $cand_sigma);
                                        last;
                                    }
                                }
                            }
                        }
                    }
                    else {
                        Rmpz_set($cur_q, $first_q);
                        while (Rmpz_cmp($cur_q, $child_max_q) <= 0) {
                            Rmpz_add_ui($tmp3, $cur_q, 1);
                            if (Rmpz_divisible_p($m_minus_1, $tmp3) && z_is_prime($cur_q)) {
                                Rmpz_mul($cand_n, $m, $cur_q);
                                Rmpz_mul($cand_sigma, $sigma, $tmp3);
                                if (exceeds_threshold($cand_n, $cand_sigma)) {
                                    record_solution($cand_n, $cand_sigma);
                                    last;
                                }
                            }
                            Rmpz_add($cur_q, $cur_q, $lcm);
                        }
                    }
                }
            }

            return;
        };

        $search->(0, 3, 0.0, 0.0, 0);

        undef $search;
        undef $process_child;
        return;
    }

    # Find the smallest Lucas-Carmichael number n in [min_str, upper_limit_str] with
    # sigma(n)/n > thresh_num_str / thresh_den_str, returning [$n, $sigma] or undef.
    my sub find_next_record ($thresh_num_str, $thresh_den_str, $min_str, $upper_limit_str) {

        set_threshold($thresh_num_str, $thresh_den_str);

        my $min_n       = Rmpz_init_set_str($min_str,         10);
        my $upper_limit = Rmpz_init_set_str($upper_limit_str, 10);

        # First interval: [min_n, 2 * min_n] (at least 2^16)
        my $interval_upper = Rmpz_init();
        Rmpz_mul_2exp($interval_upper, $min_n, 1);
        Rmpz_set_ui($interval_upper, 1 << 16)   if Rmpz_cmp_ui($interval_upper, 1 << 16) < 0;
        Rmpz_set($interval_upper, $upper_limit) if Rmpz_cmp($interval_upper, $upper_limit) > 0;

        while (1) {
            set_bound($interval_upper);
            $found_best = 0;
            search_range($min_n);

            return [Rmpz_init_set($best_n), Rmpz_init_set($best_sigma)] if $found_best;
            return undef                                                if Rmpz_cmp($interval_upper, $upper_limit) >= 0;

            # Advance to next disjoint interval: (interval_upper, 2 * interval_upper]
            Rmpz_add_ui($min_n, $interval_upper, 1);
            Rmpz_mul_2exp($interval_upper, $interval_upper, 1);
            Rmpz_set($interval_upper, $upper_limit) if Rmpz_cmp($interval_upper, $upper_limit) > 0;
        }
    }

    my sub reduce_abundancy ($n, $sigma) {
        my $g = Rmpz_init();
        Rmpz_gcd($g, $n, $sigma);
        my ($num, $den) = (Rmpz_init(), Rmpz_init());
        Rmpz_divexact($num, $sigma, $g);
        Rmpz_divexact($den, $n,     $g);
        my ($num_d, $num_e) = Rmpz_get_d_2exp($num);
        my ($den_d, $den_e) = Rmpz_get_d_2exp($den);
        my $ratio = ($num_d / $den_d) * (2.0 ** ($num_e - $den_e));
        return ($num, $den, sprintf('%.8f', $ratio));
    }

    # -----------------------------------------------------------------------
    # Generate all Lucas-Carmichael numbers with record abundancy index up to $max_limit
    # -----------------------------------------------------------------------

    my ($thresh_num, $thresh_den) = ('1', '1');
    my $min_n_str = '1';

    while (1) {
        my $res = find_next_record($thresh_num, $thresh_den, $min_n_str, $max_limit) or last;
        my ($n, $sigma) = @$res;

        my $n_str = Rmpz_get_str($n, 10);
        my ($num, $den, $approx) = reduce_abundancy($n, $sigma);
        $callback->($n_str, $approx);

        ($thresh_num, $thresh_den) = (Rmpz_get_str($num, 10), Rmpz_get_str($den, 10));

        Rmpz_add_ui($n, $n, 1);
        $min_n_str = Rmpz_get_str($n, 10);
    }
}

my $i = 1;
lucas_carmichael_abundancy_records(
    $ARGV[0] // powint(2, 256),
    sub ($n, $abundancy) {
        say "a($i) = $n  (sigma/n = $abundancy)";
        ++$i;
    }
);