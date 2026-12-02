#!/usr/bin/env perl

# Daniel Suteu
# 01 December 2026
# https://oeis.org/A356821

# Lucas-Carmichael numbers (OEIS A006972) that have an abundancy index sigma(n)/n larger
# than the abundancy index of all smaller Lucas-Carmichael numbers.
#
# Requires Math::GMPz, Math::Prime::Util >= 0.74 and Math::Prime::Util::GMP.
#
# =========================================================================================
# ALGORITHM OVERVIEW: MATHEMATICS AND OPTIMIZATIONS
# =========================================================================================
#
# 1. Mathematical Definition & Properties
#    A Lucas-Carmichael number is an odd, composite, squarefree integer n = p_1 * p_2 * ... * p_k
#    (k >= 3, with distinct odd primes 3 <= p_1 < p_2 < ... < p_k) such that (p_i + 1) | (n + 1)
#    for every prime factor p_i of n. Because n is squarefree, its abundancy index is:
#
#        I(n) = sigma(n) / n = prod_{i=1..k} (p_i + 1) / p_i = prod_{i=1..k} (1 + 1 / p_i)
#
#    To find successive abundancy records, we start with threshold T = 1/1 and lower
#    bound A = 1. Each step finds the smallest Lucas-Carmichael number n >= A with I(n) > T,
#    records n, updates T <- sigma(n)/n in lowest terms, and continues from A <- n + 1.
#
# 2. Prefix-Tree Decomposition (n = m * Q) & Congruence Constraints
#    We construct squarefree odd prefixes m = p_1 * ... * p_d (3 <= p_1 < ... < p_d) via DFS,
#    tracking m, sigma(m), and L = lcm_{p | m}(p + 1). Any completion n = m * Q (where Q = 1 or
#    Q is a product of primes > p_d) must satisfy:
#      - Coprimality: Because m | n and (p + 1) | (n + 1), gcd(m, p + 1) = 1 for every prime p | n.
#        In particular, 3 | m forbids future primes p == 2 (mod 3), and 5 | m forbids p == 4 (mod 5).
#      - Modular residue of Q: L | (n + 1) implies m * Q == -1 (mod L). Since gcd(m, L) = 1,
#        Q is restricted to the single arithmetic progression Q == -m^(-1) (mod L), i.e.,
#        Q = F + t * L for integers t >= 0, and L - 1 <= n <= B.
#
# 3. Key Algorithmic & Data-Structure Optimizations
#    - Exponential Interval Doubling & Dynamic Bound Tightening: Searches disjoint doubling
#      intervals [A, min(B_max, max(2^16, 2*A))]. Whenever a valid candidate n is discovered,
#      the active upper bound B is immediately tightened to n - 1, pruning all larger branches.
#    - 4-Way Modular Filtered Abundancy Tables: Maintains lazy cumulative tables of ln(p) and
#      ln(1 + 1/p) partitioned by gcd(m, 15) into 4 congruence classes (all odd primes; p != 2 mod 3;
#      p != 4 mod 5; and both) so upper bounds on future abundancy gain remain tight.
#    - Minimum Remaining Factors (r_min) & Root Upper Bound: Binary-searches the filtered
#      cumulative abundancy table to find the minimum number of additional primes r_min needed
#      to surpass ln(T) within log-budget ln(B/m). Since the next prime p is the smallest of at
#      least r_min remaining factors, p <= floor((B/m)^(1 / r_min)).
#    - O(1) Amortized Sliding-Window Pruning & Early Exit: As candidate primes p increase, the
#      remaining log-budget ln(B / (m*p)) decreases monotonically. A right-advancing window pointer
#      computes the maximum possible abundancy gain in O(1) amortized time, pruning unviable
#      children and terminating the p-loop immediately when the congruence class does not change.
#    - Child Congruence Lookahead & Unique-Cofactor Short-Circuiting: Computes F' == -(m*p)^(-1)
#      (mod L') before recursing, pruning subtrees with F' > floor(B/(m*p)) and directly testing
#      F' without recursion whenever F' + L' > floor(B/(m*p)) makes F' the unique candidate.
#    - Forced Cofactor Enumeration: When floor(B/m) fits in 128 bits and the arithmetic progression
#      Q = F + t*L contains sufficiently few candidates compared to the prime-counting estimate
#      of child branches, directly enumerates and factors Q in increasing order.
#    - Hybrid Last-Prime Completion (r_min = 1, Q = q): For a single prime q > p_d, divisibility
#      (q + 1) | (m*q + 1) = m*(q + 1) - (m - 1) is equivalent to (q + 1) | (m - 1), while
#      sigma(m)*(q + 1)/(m*q) > T_n/T_d yields q <= floor((sigma(m)*T_d - 1) / (T_n*m - sigma(m)*T_d)).
#      When the progression F + t*L has >= 64 steps, we iterate over divisors(m - 1); otherwise
#      we walk F + t*L directly using native integer arithmetic whenever bounds fit.
#    - Packed Binary Prime Buffer & Chunked Streaming: Stores cached primes up to 10^8 in a
#      compact binary buffer (4 bytes 'L<' below 2^32, upgrading to 8 bytes 'Q<' above 2^32) and
#      streams primes beyond 10^8 in fixed chunks without growing RAM.
# =========================================================================================

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz             qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);
use Math::Prime::Util::GMP ();

# Maximum value accepted by GMP's *_ui functions (2^32 - 1 on 32-bit GMP / Windows, 2^64 - 1 on 64-bit GMP)
my $ULONG_MAX = do {
    my $z = Rmpz_init_set_str('4294967295', 10);
    Rmpz_add_ui($z, $z, 1);
    Rmpz_fits_ulong_p($z) ? ~0 : 4294967295;
};
my $MAX_UI_PRIME = $ULONG_MAX - 2000;

# ---------------------------------------------------------------------------
# Solver factory: returns  find($thresh_num, $thresh_den, $start_str, $max_str)
# that finds the smallest Lucas-Carmichael number n in [start, max] with
# sigma(n)/n > thresh_num / thresh_den (undef if none exists).
# ---------------------------------------------------------------------------

sub make_abundant_lucas_carmichael_solver {

    my $force_bits  = 128;            # maximum bit length for forced cofactor factoring
    my $force_count = 16;             # always factor directly when at most this many candidates remain
    my $force_ratio = 0.75;           # also factor directly when candidates <= force_ratio * estimated children
    my $step_div    = 64;             # use divisors(m - 1) when last-prime progression has >= this many steps
    my $table_max   = 100_000_000;    # maximum prime cached in the packed binary table
    my $prime_chunk = 1_000_000;      # sieve chunk size for extending cache or streaming beyond table_max
    my $log2        = log(2);

    # ---- solver state ---------------------------------------------------------

    my $gmp_null = $Math::GMPz::NULL;

    my $upper_bound     = Rmpz_init();    # current inclusive upper bound B; lowered on every find
    my $log_upper_bound = 0.0;            # natural logarithm of B
    my $best_n          = Rmpz_init();
    my $best_sigma      = Rmpz_init();
    my $has_best        = 0;

    # Abundancy threshold: sigma(n)/n > target_num / target_den
    my ($target_num, $target_den) = (Rmpz_init(), Rmpz_init());
    my $log_target = 0.0;

    # Compact packed binary prime buffer: 4 bytes/prime ('L<') below 2^32,
    # upgraded on demand to 8 bytes/prime ('Q<') above 2^32.
    my $prime_buf          = '';
    my $prime_count        = 0;
    my $cached_prime_limit = 2;
    my $record_bytes       = 4;
    my $pack_fmt           = 'L<';
    my $unpack_fmt         = 'L<';

    # Decoupled abundancy log tables (extended lazily ONLY while sigma(m)/m <= T):
    #   tab 0: all odd primes                               (gcd(m, 15) == 1)
    #   tab 1: odd primes p != 2 (mod 3)                    (3 | m, 5 !| m)
    #   tab 2: odd primes p != 4 (mod 5)                    (5 | m, 3 !| m)
    #   tab 3: odd primes p != 2 (mod 3) and p != 4 (mod 5) (15 | m)
    my (@prime_log, @abundancy_log);
    my @cum_log_p          = ([0.0], [0.0], [0.0], [0.0]);
    my @cum_log_abundancy  = ([0.0], [0.0], [0.0], [0.0]);
    my @filtered_prime_idx = ([], [], [], []);
    my $log_table_count    = 0;    # number of prime indices populated in the log tables

    # Scratch GMP variables (never live across a recursive call)
    my ($tmp1, $tmp2, $tmp3, $first_cofactor, $base_residue, $cofactor, $cand_n_plus_1, $m_minus_1, $cand_n, $cand_sigma) =
      map { Rmpz_init() } 1 .. 10;
    my ($child_lcm, $child_m, $child_first_q, $max_cofactor, $min_cofactor, $max_q_by_bound, $min_q_by_lower, $root_bound) =
      map { Rmpz_init() } 1 .. 8;

    my @depth_m     = map { Rmpz_init() } 0 .. 100;    # prefix product m at every depth
    my @depth_sigma = map { Rmpz_init() } 0 .. 100;    # sigma(m) at every depth
    my @depth_lcm   = map { Rmpz_init() } 0 .. 100;    # lcm(p + 1) at every depth

    # ---- helpers --------------------------------------------------------------

    my sub mpz_log ($z) {
        my ($mantissa, $exp2) = Rmpz_get_d_2exp($z);
        return $mantissa > 0 ? log($mantissa) + $exp2 * $log2 : 0.0;
    }

    my sub set_bound ($z) {
        Rmpz_set($upper_bound, $z);
        $log_upper_bound = mpz_log($upper_bound);
    }

    my sub record_candidate ($n, $sig) {
        Rmpz_set($best_n,     $n);
        Rmpz_set($best_sigma, $sig);
        $has_best = 1;
        Rmpz_sub_ui($tmp1, $n, 1);    # strictly smaller numbers only from now on
        set_bound($tmp1);
    }

    my sub z_is_prime ($z) {
        return Rmpz_fits_ulong_p($z)
          ? is_prime(Rmpz_get_ui($z))
          : Math::Prime::Util::GMP::is_prime(Rmpz_get_str($z, 10));
    }

    # sigma(n)/n > target_num / target_den  <=>  sigma(n) * target_den > target_num * n
    my sub above_threshold ($n, $sig) {
        Rmpz_mul($tmp2, $sig, $target_den);
        Rmpz_mul($tmp3, $n,   $target_num);
        return Rmpz_cmp($tmp2, $tmp3) > 0;
    }

    my sub upgrade_prime_table {
        return if $record_bytes == 8;

        my $new_buf = '';
        for (my $offset = 0 ; $offset < $prime_count ; $offset += 100_000) {
            my $take = $prime_count - $offset;
            $take = 100_000 if $take > 100_000;
            my @primes_slice = unpack('L<*', substr($prime_buf, $offset * 4, $take * 4));
            $new_buf .= pack('Q<*', @primes_slice);
        }

        $prime_buf    = $new_buf;
        $record_bytes = 8;
        $pack_fmt     = 'Q<';
        $unpack_fmt   = 'Q<';
    }

    my sub prime_at ($idx) {
        return unpack($unpack_fmt, substr($prime_buf, $idx * $record_bytes, $record_bytes));
    }

    # Extend packed binary prime buffer up to $limit in fixed chunks
    my sub extend_primes ($limit) {
        return if $limit <= $cached_prime_limit;

        for (my $lo = $cached_prime_limit + 1 ; $lo <= $limit ; $lo += $prime_chunk) {
            my $hi = $lo + $prime_chunk - 1;
            $hi = $limit if $hi > $limit;
            upgrade_prime_table() if $hi > 0xffffffff && $record_bytes == 4;

            my $list = primes($lo, $hi);
            $prime_buf .= pack($pack_fmt . '*', @$list);
            $prime_count += scalar(@$list);
        }

        $cached_prime_limit = $limit;
    }

    # Ensure packed table covers index $idx (up to $table_max)
    my sub ensure_prime_index ($idx) {
        while ($idx >= $prime_count && $cached_prime_limit < $table_max) {
            my $next_limit = $cached_prime_limit < 1024 ? 2048 : 2 * $cached_prime_limit;
            $next_limit = $table_max if $next_limit > $table_max;
            extend_primes($next_limit);
        }
    }

    # Lazily extend abundancy log tables up to prime index $target_idx (inclusive)
    my sub extend_log_tables ($target_idx) {
        return if $target_idx < $log_table_count;

        ensure_prime_index($target_idx);
        my $end = $target_idx < $prime_count ? $target_idx : ($prime_count - 1);
        return if $end < $log_table_count;

        my ($c0, $c1, $c2, $c3) = @cum_log_p;
        my ($a0, $a1, $a2, $a3) = @cum_log_abundancy;
        my ($x0, $x1, $x2, $x3) = @filtered_prime_idx;

        # Unpack slice in bulk to avoid repeated substr/unpack overhead
        my $take  = $end - $log_table_count + 1;
        my @slice = unpack($unpack_fmt . '*', substr($prime_buf, $log_table_count * $record_bytes, $take * $record_bytes));

        foreach my $p (@slice) {
            my ($log_p, $log_ab) = (log($p), log(1 + 1 / $p));
            push @prime_log,     $log_p;
            push @abundancy_log, $log_ab;

            push @$x0, scalar(@$c0) - 1;
            push @$c0, $c0->[-1] + $log_p;
            push @$a0, $a0->[-1] + $log_ab;

            my $ok_mod3 = ($p % 3 != 2);
            my $ok_mod5 = ($p % 5 != 4);

            push @$x1, scalar(@$c1) - 1;
            if ($ok_mod3) {
                push @$c1, $c1->[-1] + $log_p;
                push @$a1, $a1->[-1] + $log_ab;
            }

            push @$x2, scalar(@$c2) - 1;
            if ($ok_mod5) {
                push @$c2, $c2->[-1] + $log_p;
                push @$a2, $a2->[-1] + $log_ab;
            }

            push @$x3, scalar(@$c3) - 1;
            if ($ok_mod3 && $ok_mod5) {
                push @$c3, $c3->[-1] + $log_p;
                push @$a3, $a3->[-1] + $log_ab;
            }
        }

        $log_table_count = $end + 1;
    }

    # Ensure filtered table $filter_tab has enough primes past $start_fidx to exceed $log_budget
    my sub ensure_budget ($filter_tab, $start_fidx, $log_budget) {
        my $cump = $cum_log_p[$filter_tab];
        while ($#$cump <= $start_fidx || $cump->[-1] - $cump->[$start_fidx] <= $log_budget + 1e-12) {
            my $prev = $log_table_count;
            extend_log_tables($log_table_count < 512 ? 1024 : 2 * $log_table_count - 1);
            last if $log_table_count == $prev;
        }
    }

    # Minimum number of primes >= prime_at($prime_idx) (in filtered table $filter_tab) needed so that
    # current log(sigma(m)/m) = $log_abundancy exceeds $log_target. Returns ($min_primes_rem, $possible).
    my sub min_primes_needed ($filter_tab, $prime_idx, $log_abundancy, $total_log_budget, $min_needed_factors) {
        my $needed_gain = $log_target - $log_abundancy - 1e-12;
        return ($min_needed_factors, 1) if $needed_gain <= 0.0;

        extend_log_tables($prime_idx);
        return ($min_needed_factors, 1) if $prime_idx >= $log_table_count;

        my $start_fidx = $filtered_prime_idx[$filter_tab][$prime_idx];
        my $cump       = $cum_log_p[$filter_tab];
        my $cumab      = $cum_log_abundancy[$filter_tab];

        while ($#$cumab <= $start_fidx + $min_needed_factors || $cumab->[-1] - $cumab->[$start_fidx] <= $needed_gain) {

            # Stop immediately if the smallest primes needed already exceed the logarithmic budget log(B/m)
            return ($min_needed_factors, 0)
              if $#$cump > $start_fidx + $min_needed_factors
              && $cump->[-1] - $cump->[$start_fidx] > $total_log_budget + 1e-12;

            my $prev = $log_table_count;
            extend_log_tables($log_table_count < 512 ? 1024 : 2 * $log_table_count - 1);
            return ($min_needed_factors, 1) if $log_table_count == $prev;
        }

        # Binary search for smallest r >= $min_needed_factors with cumab[start_fidx + r] - cumab[start_fidx] > needed_gain
        my ($lo, $hi) = ($min_needed_factors, $#$cumab - $start_fidx);
        my $base_ab = $cumab->[$start_fidx];
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            if   ($cumab->[$start_fidx + $mid] - $base_ab > $needed_gain) { $hi = $mid }
            else                                                          { $lo = $mid + 1 }
        }

        return ($lo, 0) if $cump->[$start_fidx + $lo] - $cump->[$start_fidx] > $total_log_budget + 1e-12;
        return ($lo, 1);
    }

    # Test whether candidate cofactor Q (with all prime factors >= $p_min and at least
    # $min_factors prime factors) yields a valid Lucas-Carmichael number n = m * Q with sigma(n)/n > T.
    # Sets $cand_n and $cand_sigma on success.
    my sub test_cofactor ($m_cur, $sig_cur, $cand_cofactor, $p_min, $min_factors) {

        if (Rmpz_fits_ulong_p($cand_cofactor)) {
            my $q_ui = Rmpz_get_ui($cand_cofactor);
            return 0 if !is_rough($q_ui, $p_min);

            # If Q < p_min^2, Q cannot be composite -> Q must be prime and (Q + 1) | (m - 1)
            if ($q_ui < $ULONG_MAX && $p_min <= 4294967295 && $q_ui < $p_min * $p_min) {
                return 0 if $min_factors > 1;
                Rmpz_sub_ui($m_minus_1, $m_cur, 1);
                return 0 if !Rmpz_divisible_ui_p($m_minus_1, $q_ui + 1);
                return 0 if !is_prime($q_ui);
                Rmpz_mul_ui($cand_n,     $m_cur,   $q_ui);
                Rmpz_mul_ui($cand_sigma, $sig_cur, $q_ui + 1);
                return above_threshold($cand_n, $cand_sigma);
            }

            my @factors = factor_exp($q_ui);
            return 0 if @factors < $min_factors;

            Rmpz_mul_ui($cand_n, $m_cur, $q_ui);
            Rmpz_add_ui($cand_n_plus_1, $cand_n, 1);
            Rmpz_set($cand_sigma, $sig_cur);

            for my $pe (@factors) {
                my ($prime, $exp) = @$pe;
                return 0 if $exp != 1;
                return 0 if !Rmpz_divisible_ui_p($cand_n_plus_1, $prime + 1);
                Rmpz_mul_ui($cand_sigma, $cand_sigma, $prime + 1);
            }

            return above_threshold($cand_n, $cand_sigma);
        }

        my $q_str = Rmpz_get_str($cand_cofactor, 10);
        return 0 if !is_rough($q_str, $p_min);

        my @factors = factor_exp($q_str);
        return 0 if @factors < $min_factors;

        Rmpz_mul($cand_n, $m_cur, $cand_cofactor);
        Rmpz_add_ui($cand_n_plus_1, $cand_n, 1);
        Rmpz_set($cand_sigma, $sig_cur);

        for my $pe (@factors) {
            my ($prime, $exp) = @$pe;
            return 0 if $exp != 1;
            if (!ref($prime) && $prime < $ULONG_MAX) {
                return 0 if !Rmpz_divisible_ui_p($cand_n_plus_1, $prime + 1);
                Rmpz_mul_ui($cand_sigma, $cand_sigma, $prime + 1);
            }
            else {
                Rmpz_set_str($tmp3, "$prime", 10);
                Rmpz_add_ui($tmp3, $tmp3, 1);
                return 0 if !Rmpz_divisible_p($cand_n_plus_1, $tmp3);
                Rmpz_mul($cand_sigma, $cand_sigma, $tmp3);
            }
        }

        return above_threshold($cand_n, $cand_sigma);
    }

    # ---- search of numbers n = m * Q (Q = 1 or product of larger primes) -------

    my sub search_root ($min_n_in) {

        my $lower_bound = Rmpz_init_set($min_n_in);

        Rmpz_set_ui($depth_m[0],     1);
        Rmpz_set_ui($depth_sigma[0], 1);
        Rmpz_set_ui($depth_lcm[0],   1);

        # Search node: m = $depth_m[$depth], sigma(m) = $depth_sigma[$depth], L = $depth_lcm[$depth];
        # next primes >= $min_prime. If $prime_idx >= 0, $min_prime = prime_at($prime_idx);
        # if $prime_idx < 0, $min_prime = $p_min (beyond cached table).
        # $filter_tab is the filtered prime table index (0..3) determined by gcd(m, 15).
        my $search;
        $search = sub ($depth, $p_min, $prime_idx, $log_m, $log_abundancy, $filter_tab) {

            my $m   = $depth_m[$depth];
            my $sig = $depth_sigma[$depth];
            my $lcm = $depth_lcm[$depth];

            # ---- n = m itself (cofactor Q = 1; requires >= 3 prime factors) ----
            if ($depth >= 3 && Rmpz_cmp($m, $lower_bound) >= 0) {
                Rmpz_add_ui($tmp1, $m, 1);
                if (Rmpz_divisible_p($tmp1, $lcm) && above_threshold($m, $sig)) {
                    record_candidate($m, $sig);
                }
            }

            if ($prime_idx >= 0) {
                ensure_prime_index($prime_idx + 2);
                $prime_idx = -1 if $prime_idx >= $prime_count;
            }
            my $min_prime = ($prime_idx >= 0) ? prime_at($prime_idx) : $p_min;

            Rmpz_fdiv_q($max_q_by_bound, $upper_bound, $m);
            return if Rmpz_cmp_ui($max_q_by_bound, $min_prime) < 0;

            # Minimum number of remaining primes needed to exceed threshold T
            my $min_needed_factors = ($depth >= 2) ? 1 : (3 - $depth);
            my ($min_primes_rem, $possible) =
              ($prime_idx >= 0)
              ? min_primes_needed($filter_tab, $prime_idx, $log_abundancy, $log_upper_bound - $log_m, $min_needed_factors)
              : ($min_needed_factors, 1);
            return if !$possible;

            # Any completion with >= r_min primes has smallest prime <= floor((B / m)^(1 / r_min))
            my $max_next_prime;
            if ($min_primes_rem <= 2) {
                Rmpz_sqrt($root_bound, $max_q_by_bound);
                $max_next_prime = Rmpz_fits_ulong_p($root_bound) ? Rmpz_get_ui($root_bound) : $MAX_UI_PRIME;
            }
            else {
                Rmpz_root($root_bound, $max_q_by_bound, $min_primes_rem);
                $max_next_prime = Rmpz_fits_ulong_p($root_bound) ? Rmpz_get_ui($root_bound) : $MAX_UI_PRIME;
                return if $max_next_prime < $min_prime;
            }
            $max_next_prime = $MAX_UI_PRIME if $max_next_prime > $MAX_UI_PRIME;

            Rmpz_cdiv_q($min_q_by_lower, $lower_bound, $m);    # Q >= ceil(A / m)

            # Since L | (m*Q + 1), Q == -m^(-1) (mod L)
            my $has_base_residue = 0;
            if (Rmpz_cmp_ui($lcm, 1) > 0) {
                Rmpz_invert($base_residue, $m, $lcm) or return;
                Rmpz_sub($base_residue, $lcm, $base_residue);
                $has_base_residue = 1;
            }

            # ---- forced completion -------------------------------------------
            # Every completion is n = m*Q with m*Q == -1 (mod L): Q = F + t*L.
            if ($has_base_residue) {

                Rmpz_set($first_cofactor, $base_residue);

                # Q >= max(min_prime, ceil(A / m))
                Rmpz_set_ui($min_cofactor, $min_prime);
                Rmpz_set($min_cofactor, $min_q_by_lower) if Rmpz_cmp($min_q_by_lower, $min_cofactor) > 0;

                if (Rmpz_cmp($first_cofactor, $min_cofactor) < 0) {
                    Rmpz_sub($tmp1, $min_cofactor, $first_cofactor);
                    Rmpz_cdiv_q($tmp1, $tmp1, $lcm);
                    Rmpz_addmul($first_cofactor, $tmp1, $lcm);
                }

                return if Rmpz_cmp($first_cofactor, $max_q_by_bound) > 0;    # no candidate at all

                if (Rmpz_sizeinbase($max_q_by_bound, 2) <= $force_bits) {

                    Rmpz_sub($tmp1, $max_q_by_bound, $first_cofactor);
                    Rmpz_fdiv_q($tmp1, $tmp1, $lcm);

                    if (Rmpz_fits_ulong_p($tmp1)) {

                        my $cand_count = Rmpz_get_ui($tmp1) + 1;

                        # Compare candidate count against prime-counting estimate of child branches
                        my $threshold_count = $force_count;
                        if ($max_next_prime > $min_prime) {
                            my $by_cost = $force_ratio * ($max_next_prime / log($max_next_prime) - $min_prime / log($min_prime > 2 ? $min_prime : 3));
                            $threshold_count = $by_cost if $by_cost > $threshold_count;
                        }

                        if ($cand_count <= $threshold_count) {

                            Rmpz_set($cofactor, $first_cofactor);
                            my $min_f = ($depth >= 2) ? 1 : (3 - $depth);

                            while (Rmpz_cmp($cofactor, $max_q_by_bound) <= 0) {
                                if (test_cofactor($m, $sig, $cofactor, $min_prime, $min_f)) {
                                    record_candidate($cand_n, $cand_sigma);
                                    return;    # candidates are strictly increasing
                                }
                                Rmpz_add($cofactor, $cofactor, $lcm);
                            }

                            return;
                        }
                    }
                }
            }

            # ---- children: primes p <= max_next_prime --------------------------------
            if ($depth + 1 >= scalar(@depth_m)) {
                push @depth_m,     Rmpz_init();
                push @depth_sigma, Rmpz_init();
                push @depth_lcm,   Rmpz_init();
            }

            my $next_depth_m   = $depth_m[$depth + 1];
            my $next_depth_sig = $depth_sigma[$depth + 1];
            my $next_depth_lcm = $depth_lcm[$depth + 1];

            # Right-advancing sliding-window pointer state for child abundancy pruning
            my @window_end_fidx = (-1, -1, -1, -1);

            # Evaluate a single candidate prime p (with next two primes p_next1, p_next2
            # and child table index child_prime_idx, or -1 if beyond cached table).
            # Returns 0 if monotone abundancy bound terminates the loop, 1 otherwise.
            my $visit_prime = sub ($p, $log_p, $log_ab_p, $p_next1, $p_next2, $child_prime_idx, $idx_for_viability) {

                my $rem_log_budget = $log_upper_bound - $log_m - $log_p;
                return 0 if $rem_log_budget < -1e-12;

                # Cheapest filter first: p + 1 must be coprime to m
                return 1 if Rmpz_gcd_ui($gmp_null, $m, $p + 1) != 1;

                # Filtered table for child m' = m * p
                my $child_tab = $filter_tab;
                $child_tab |= 1 if $p == 3;
                $child_tab |= 2 if $p == 5;

                # Monotone abundancy check with O(1) amortized sliding window
                my $child_log_ab = $log_abundancy + $log_ab_p;
                if ($child_log_ab <= $log_target + 1e-12 && $idx_for_viability >= 0) {
                    extend_log_tables($idx_for_viability + 1);
                    if ($idx_for_viability + 1 < $log_table_count) {
                        my $start_fidx = $filtered_prime_idx[$child_tab][$idx_for_viability + 1];
                        my $cump       = $cum_log_p[$child_tab];
                        my $base_log_p = $cump->[$start_fidx];

                        ensure_budget($child_tab, $start_fidx, $rem_log_budget);

                        my $end_fidx = $window_end_fidx[$child_tab];
                        if ($end_fidx < $start_fidx) {
                            my ($lo_b, $hi_b) = ($start_fidx, $#$cump);
                            while ($lo_b < $hi_b) {
                                my $mid = ($lo_b + $hi_b + 1) >> 1;
                                if   ($cump->[$mid] - $base_log_p <= $rem_log_budget + 1e-12) { $lo_b = $mid }
                                else                                                          { $hi_b = $mid - 1 }
                            }
                            $end_fidx = $lo_b;
                        }
                        else {
                            $end_fidx = $#$cump if $end_fidx > $#$cump;
                            while ($end_fidx < $#$cump && $cump->[$end_fidx + 1] - $base_log_p <= $rem_log_budget + 1e-12) {
                                ++$end_fidx;
                            }
                            while ($end_fidx > $start_fidx && $cump->[$end_fidx] - $base_log_p > $rem_log_budget + 1e-12) {
                                --$end_fidx;
                            }
                        }
                        $window_end_fidx[$child_tab] = $end_fidx;

                        my $max_gain = $cum_log_abundancy[$child_tab][$end_fidx] - $cum_log_abundancy[$child_tab][$start_fidx];
                        if ($child_log_ab + $max_gain <= $log_target - 1e-12) {

                            # If congruence class is unchanged, all larger primes also fail
                            return ($child_tab == $filter_tab) ? 0 : 1;
                        }
                    }
                }

                Rmpz_lcm_ui($child_lcm, $lcm, $p + 1);

                # L' divides n + 1, hence L' <= n + 1 <= B + 1 (i.e. L' - 1 <= n <= B)
                Rmpz_sub_ui($tmp1, $child_lcm, 1);
                return 1 if Rmpz_cmp($tmp1, $upper_bound) > 0;

                Rmpz_mul_ui($child_m, $m, $p);

                # Completions Q' satisfy Q' == -(m')^(-1) (mod L'), Q' = 1 or Q' > p
                Rmpz_invert($child_first_q, $child_m, $child_lcm) or return 1;
                Rmpz_sub($child_first_q, $child_lcm, $child_first_q);

                if (Rmpz_cmp_ui($child_first_q, 1) == 0) {

                    # Check Q' = 1 (n = m' itself) directly
                    if ($depth + 1 >= 3 && Rmpz_cmp($child_m, $lower_bound) >= 0) {
                        Rmpz_mul_ui($tmp1, $sig, $p + 1);
                        if (above_threshold($child_m, $tmp1)) {
                            record_candidate($child_m, $tmp1);
                            return 1;    # B is now m' - 1, so no Q' > 1 can fit
                        }
                    }
                }

                # Lower bound min_cofactor for Q' > 1: at least p_next1 (or p_next1 * p_next2 at depth = 0) and ceil(A / m')
                if ($depth == 0) {
                    Rmpz_set_ui($min_cofactor, $p_next1);
                    Rmpz_mul_ui($min_cofactor, $min_cofactor, $p_next2);
                }
                else {
                    Rmpz_set_ui($min_cofactor, $p_next1);
                }
                Rmpz_cdiv_q($tmp1, $lower_bound, $child_m);
                Rmpz_set($min_cofactor, $tmp1) if Rmpz_cmp($tmp1, $min_cofactor) > 0;

                if (Rmpz_cmp($child_first_q, $min_cofactor) < 0) {
                    Rmpz_sub($tmp1, $min_cofactor, $child_first_q);
                    Rmpz_cdiv_q($tmp1, $tmp1, $child_lcm);
                    Rmpz_addmul($child_first_q, $tmp1, $child_lcm);
                }

                Rmpz_fdiv_q($max_cofactor, $upper_bound, $child_m);

                return 1 if Rmpz_cmp($child_first_q, $max_cofactor) > 0;

                # If F' + L' > Q', F' is the UNIQUE candidate Q' in the entire child subtree
                Rmpz_sub($tmp1, $max_cofactor, $child_first_q);
                if (Rmpz_cmp($tmp1, $child_lcm) < 0 && Rmpz_sizeinbase($child_first_q, 2) <= $force_bits) {
                    Rmpz_mul_ui($tmp3, $sig, $p + 1);
                    my $min_f = ($depth + 1 >= 3) ? 1 : (3 - ($depth + 1));
                    if (test_cofactor($child_m, $tmp3, $child_first_q, $p_next1, $min_f)) {
                        record_candidate($cand_n, $cand_sigma);
                    }
                    return 1;
                }

                Rmpz_set($next_depth_lcm, $child_lcm);
                Rmpz_set($next_depth_m,   $child_m);
                Rmpz_mul_ui($next_depth_sig, $sig, $p + 1);

                $search->($depth + 1, $p_next1, $child_prime_idx, $log_m + $log_p, $child_log_ab, $child_tab);
                return 1;
            };

            my $done_children = 0;
            my $stream_from   = $min_prime;

            # 1) Iterate packed in-memory prime table first
            if ($prime_idx >= 0) {
                for (my $i = $prime_idx ; ; ++$i) {
                    ensure_prime_index($i + 2);
                    last if $i >= $prime_count;

                    my $p = prime_at($i);
                    if ($p > $max_next_prime) {
                        $done_children = 1;
                        last;
                    }

                    my ($p_next1, $p_next2, $child_prime_idx);
                    if ($i + 2 < $prime_count) {
                        $p_next1         = prime_at($i + 1);
                        $p_next2         = prime_at($i + 2);
                        $child_prime_idx = $i + 1;
                    }
                    elsif ($i + 1 < $prime_count) {
                        $p_next1         = prime_at($i + 1);
                        $p_next2         = next_prime($p_next1);
                        $child_prime_idx = $i + 1;
                    }
                    else {
                        $p_next1         = next_prime($p);
                        $p_next2         = next_prime($p_next1);
                        $child_prime_idx = -1;
                    }

                    my ($log_p, $log_ab_p) =
                        ($i < $log_table_count)
                      ? ($prime_log[$i], $abundancy_log[$i])
                      : (log($p), log(1 + 1 / $p));

                    if (!$visit_prime->($p, $log_p, $log_ab_p, $p_next1, $p_next2, $child_prime_idx, $i)) {
                        $done_children = 1;
                        last;
                    }
                }

                $stream_from = $cached_prime_limit + 1 if !$done_children;
            }

            # 2) Stream primes beyond $table_max in fixed chunks without growing RAM
            if (!$done_children && $stream_from <= $max_next_prime) {
                for (my $chunk_lo = $stream_from ; $chunk_lo <= $max_next_prime ; $chunk_lo += $prime_chunk) {
                    my $chunk_hi = $chunk_lo + $prime_chunk - 1;
                    $chunk_hi = $max_next_prime if $chunk_hi > $max_next_prime;

                    my $list = primes($chunk_lo, $chunk_hi);
                    my $last = $#$list;

                    for (my $k = 0 ; $k <= $last ; ++$k) {
                        my $p = $list->[$k];
                        last if $p > $max_next_prime;

                        my $p_next1 = ($k + 1 <= $last) ? $list->[$k + 1] : next_prime($p);
                        my $p_next2 = ($k + 2 <= $last) ? $list->[$k + 2] : next_prime($p_next1);

                        if (!$visit_prime->($p, log($p), log(1 + 1 / $p), $p_next1, $p_next2, -1, -1)) {
                            $done_children = 1;
                            last;
                        }
                    }

                    last if $done_children;
                }
            }

            # ---- single primes q > max_next_prime: (q + 1) | (m - 1), q == -m^(-1) (mod L), q < abundancy bound ----
            # Possible only when min_primes_rem == 1 (so a single prime can still reach threshold T).
            if ($has_base_residue && $depth >= 2 && $min_primes_rem == 1) {

                Rmpz_set($first_cofactor, $base_residue);

                # q > max_next_prime, q >= min_prime, q >= ceil(A / m)
                Rmpz_set_ui($min_cofactor, $max_next_prime + 1);
                Rmpz_set_ui($tmp1,         $min_prime);
                Rmpz_set($min_cofactor, $tmp1)           if Rmpz_cmp($tmp1,           $min_cofactor) > 0;
                Rmpz_set($min_cofactor, $min_q_by_lower) if Rmpz_cmp($min_q_by_lower, $min_cofactor) > 0;

                if (Rmpz_cmp($first_cofactor, $min_cofactor) < 0) {
                    Rmpz_sub($tmp1, $min_cofactor, $first_cofactor);
                    Rmpz_cdiv_q($tmp1, $tmp1, $lcm);
                    Rmpz_addmul($first_cofactor, $tmp1, $lcm);
                }

                Rmpz_fdiv_q($max_cofactor, $upper_bound, $m);    # B may have been lowered

                # (q + 1) divides even m - 1:  q <= m - 2
                Rmpz_sub_ui($tmp1, $m, 2);
                Rmpz_set($max_cofactor, $tmp1) if Rmpz_cmp($tmp1, $max_cofactor) < 0;

                # If m is below threshold: sigma(m)*(q+1)*target_den > target_num*m*q
                # <=> q < sigma(m)*target_den / (target_num*m - sigma(m)*target_den)
                Rmpz_mul($tmp1, $sig, $target_den);
                Rmpz_mul($tmp2, $m,   $target_num);
                if (Rmpz_cmp($tmp2, $tmp1) > 0) {
                    Rmpz_sub($tmp2, $tmp2, $tmp1);
                    Rmpz_sub_ui($tmp1, $tmp1, 1);
                    Rmpz_fdiv_q($tmp1, $tmp1, $tmp2);    # q <= floor((sigma*target_den - 1) / (target_num*m - sigma*target_den))
                    Rmpz_set($max_cofactor, $tmp1) if Rmpz_cmp($tmp1, $max_cofactor) < 0;
                }

                return if Rmpz_cmp($first_cofactor, $max_cofactor) > 0;

                Rmpz_sub_ui($m_minus_1, $m, 1);          # m - 1

                Rmpz_sub($tmp1, $max_cofactor, $first_cofactor);
                Rmpz_fdiv_q($tmp1, $tmp1, $lcm);         # number of steps - 1

                # Many steps: iterate over divisors d = q + 1 of m - 1 instead
                if (Rmpz_fits_ulong_p($tmp1) && Rmpz_get_ui($tmp1) >= $step_div) {

                    Rmpz_add_ui($tmp1, $max_cofactor, 1);    # d <= max_cofactor + 1
                    my $bounds_fit_ulong = Rmpz_fits_ulong_p($tmp1) && Rmpz_fits_ulong_p($lcm);

                    if ($bounds_fit_ulong) {
                        my $max_divisor   = Rmpz_get_ui($tmp1);
                        my $f_ui          = Rmpz_get_ui($first_cofactor);
                        my $lcm_ui        = Rmpz_get_ui($lcm);
                        my $min_divisor   = $f_ui + 1;
                        my $m_minus_1_val = Rmpz_fits_ulong_p($m_minus_1) ? Rmpz_get_ui($m_minus_1) : Rmpz_get_str($m_minus_1, 10);

                        foreach my $divisor (divisors($m_minus_1_val, $max_divisor)) {
                            next if $divisor < $min_divisor;
                            next if $divisor & 1;
                            next if ($divisor - $min_divisor) % $lcm_ui != 0;
                            my $q_val = $divisor - 1;
                            next if !is_prime($q_val);
                            Rmpz_mul_ui($cand_n,     $m,   $q_val);
                            Rmpz_mul_ui($cand_sigma, $sig, $q_val + 1);
                            if (above_threshold($cand_n, $cand_sigma)) {
                                record_candidate($cand_n, $cand_sigma);
                                last;
                            }
                        }
                    }
                    else {
                        my $max_divisor   = Rmpz_get_str($tmp1, 10);
                        my $m_minus_1_val = Rmpz_fits_ulong_p($m_minus_1) ? Rmpz_get_ui($m_minus_1) : Rmpz_get_str($m_minus_1, 10);

                        foreach my $divisor (divisors($m_minus_1_val, $max_divisor)) {
                            if (!ref($divisor) && $divisor - 1 <= $ULONG_MAX) {
                                Rmpz_set_ui($cofactor, $divisor - 1);
                            }
                            else {
                                Rmpz_set_str($cofactor, "$divisor", 10);
                                Rmpz_sub_ui($cofactor, $cofactor, 1);
                            }
                            next if Rmpz_cmp($cofactor, $first_cofactor) < 0;
                            last if Rmpz_cmp($cofactor, $max_cofactor) > 0;
                            Rmpz_sub($tmp1, $cofactor, $first_cofactor);
                            next if !Rmpz_divisible_p($tmp1, $lcm);
                            next if !z_is_prime($cofactor);
                            Rmpz_mul($cand_n, $m, $cofactor);
                            Rmpz_add_ui($tmp3, $cofactor, 1);
                            Rmpz_mul($cand_sigma, $sig, $tmp3);

                            if (above_threshold($cand_n, $cand_sigma)) {
                                record_candidate($cand_n, $cand_sigma);
                                last;
                            }
                        }
                    }
                }

                # Few steps: walk arithmetic progression in native integers when max_cofactor < ULONG_MAX and lcm fit
                elsif (Rmpz_fits_ulong_p($max_cofactor) && Rmpz_fits_ulong_p($lcm) && Rmpz_get_ui($max_cofactor) < $ULONG_MAX) {
                    my ($q_val, $q_max_val, $lcm_val) = (Rmpz_get_ui($first_cofactor), Rmpz_get_ui($max_cofactor), Rmpz_get_ui($lcm));
                    if (Rmpz_fits_ulong_p($m_minus_1)) {
                        my $m_minus_1_ui = Rmpz_get_ui($m_minus_1);
                        while ($q_val <= $q_max_val) {
                            if ($m_minus_1_ui % ($q_val + 1) == 0 && is_prime($q_val)) {
                                Rmpz_mul_ui($cand_n,     $m,   $q_val);
                                Rmpz_mul_ui($cand_sigma, $sig, $q_val + 1);
                                if (above_threshold($cand_n, $cand_sigma)) {
                                    record_candidate($cand_n, $cand_sigma);
                                    last;
                                }
                            }
                            last if $q_max_val - $q_val < $lcm_val;
                            $q_val += $lcm_val;
                        }
                    }
                    else {
                        while ($q_val <= $q_max_val) {
                            if (Rmpz_divisible_ui_p($m_minus_1, $q_val + 1) && is_prime($q_val)) {
                                Rmpz_mul_ui($cand_n,     $m,   $q_val);
                                Rmpz_mul_ui($cand_sigma, $sig, $q_val + 1);
                                if (above_threshold($cand_n, $cand_sigma)) {
                                    record_candidate($cand_n, $cand_sigma);
                                    last;
                                }
                            }
                            last if $q_max_val - $q_val < $lcm_val;
                            $q_val += $lcm_val;
                        }
                    }
                }
                else {
                    Rmpz_set($cofactor, $first_cofactor);
                    while (Rmpz_cmp($cofactor, $max_cofactor) <= 0) {
                        Rmpz_add_ui($tmp3, $cofactor, 1);
                        if (Rmpz_divisible_p($m_minus_1, $tmp3) && z_is_prime($cofactor)) {
                            Rmpz_mul($cand_n,     $m,   $cofactor);
                            Rmpz_mul($cand_sigma, $sig, $tmp3);
                            if (above_threshold($cand_n, $cand_sigma)) {
                                record_candidate($cand_n, $cand_sigma);
                                last;
                            }
                        }
                        Rmpz_add($cofactor, $cofactor, $lcm);
                    }
                }
            }

            return;
        };

        $search->(0, 3, 0, 0.0, 0.0, 0);
        undef $search;
        return;
    }

    # ---- returned solver closure ----------------------------------------------

    return sub ($thresh_num, $thresh_den, $start_str, $max_str) {

        Rmpz_set_str($target_num, "$thresh_num", 10);
        Rmpz_set_str($target_den, "$thresh_den", 10);
        $log_target = mpz_log($target_num) - mpz_log($target_den);

        my $lower_bound = Rmpz_init_set_str("$start_str", 10);
        my $max_bound   = Rmpz_init_set_str("$max_str",   10);

        # First interval: [A, 2*A] (at least 2^16)
        my $interval_upper = Rmpz_init();
        Rmpz_mul_2exp($interval_upper, $lower_bound, 1);
        Rmpz_set_ui($interval_upper, 1 << 16) if Rmpz_cmp_ui($interval_upper, 1 << 16) < 0;
        Rmpz_set($interval_upper, $max_bound) if Rmpz_cmp($interval_upper, $max_bound) > 0;

        while (1) {

            set_bound($interval_upper);
            $has_best = 0;

            search_root($lower_bound);

            if ($has_best) {
                return [Rmpz_init_set($best_n), Rmpz_init_set($best_sigma)];
            }

            return undef if Rmpz_cmp($interval_upper, $max_bound) >= 0;

            # Intervals do not overlap: next starts above previous bound
            Rmpz_add_ui($lower_bound, $interval_upper, 1);
            Rmpz_mul_2exp($interval_upper, $interval_upper, 1);
            Rmpz_set($interval_upper, $max_bound) if Rmpz_cmp($interval_upper, $max_bound) > 0;
        }
    };
}

# Reduce sigma(n)/n to lowest terms and compute decimal approximation
sub reduce_abundancy ($n, $sig) {
    my $gcd_val = Rmpz_init();
    Rmpz_gcd($gcd_val, $n, $sig);
    my ($num, $den) = (Rmpz_init(), Rmpz_init());
    Rmpz_divexact($num, $sig, $gcd_val);
    Rmpz_divexact($den, $n,   $gcd_val);
    my ($num_d, $num_e) = Rmpz_get_d_2exp($num);
    my ($den_d, $den_e) = Rmpz_get_d_2exp($den);
    my $ratio = ($num_d / $den_d) * (2.0 ** ($num_e - $den_e));
    return ($num, $den, sprintf('%.8f', $ratio));
}

# Generate Lucas-Carmichael abundancy records up to $max_limit
sub find_abundant_lucas_carmichael_records ($max_limit) {

    my $find = make_abundant_lucas_carmichael_solver();

    # Every term is the least Lucas-Carmichael number whose abundancy index exceeds the previous one
    my $thresh_num = '1';
    my $thresh_den = '1';
    my $from       = '1';

    for (my $i = 1 ; ; ++$i) {
        my $res = $find->($thresh_num, $thresh_den, $from, $max_limit) or last;
        my ($n, $sig) = @$res;

        my ($num, $den, $approx) = reduce_abundancy($n, $sig);
        my $n_str = Rmpz_get_str($n, 10);
        say "a($i) = $n_str   (sigma/n = $approx)";

        ($thresh_num, $thresh_den) = (Rmpz_get_str($num, 10), Rmpz_get_str($den, 10));

        my $next = Rmpz_init();
        Rmpz_add_ui($next, $n, 1);
        $from = Rmpz_get_str($next, 10);
    }
}

find_abundant_lucas_carmichael_records($ARGV[0] // powint(2, 256));
