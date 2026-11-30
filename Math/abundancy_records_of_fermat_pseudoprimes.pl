#!/usr/bin/env perl

# Daniel Suteu (with assistance from Google Gemini and Claude AI)
# 29 November 2026
# https://oeis.org/A328691

# Generate record-abundancy Poulet numbers (OEIS A328691): base-2 Fermat pseudoprimes n
# (composite n with 2^(n-1) == 1 mod n) whose abundancy index sigma(n)/n exceeds that of all
# smaller Poulet numbers.  This version is certified only for n <= 2^128; see below.
#
# Requires Math::GMPz and Math::Prime::Util >= 0.74.
#
# How the search works
# --------------------
# A Poulet number is odd, and n = prod p^e is a Poulet number iff ord_{p^e}(2) | n-1 for every
# p^e || n; with z_p = ord_p(2) this is z_p | n-1 (for e = 1), and e >= 2 is possible only
# when 2^z_p == 1 (mod p^2), i.e. p is a base-2 Wieferich prime.  The only two known are 1093 and
# 3511.  PrimeGrid completed a search for base-2 Wieferich primes below 2^64 with no further
# examples (see https://mathworld.wolfram.com/WieferichPrime.html).  Consequently the two-prime
# list below is complete for n <= 2^128: if p^2 | n <= 2^128 then p < 2^64.  Beyond this range,
# this program must not be treated as complete unless the Wieferich-prime search is extended.
# For each permitted prime power, ord_{p^e}(2) = z_p.  With L = lcm(z_p) we need
# n == 1 (mod L) and gcd(n, L) = 1.
#
# In each recursive branch, newly chosen squarefree prime factors are increasing.  A node (m, L)
# represents completions n = m*Q by a squarefree cofactor Q; for a Wieferich-power starting base,
# Q may also contain primes smaller than a prime already present in m, so those base primes are
# explicitly excluded.  The abundancy gives very strong pruning:
#
#   * sigma(n)/n is the product of the (1 + 1/p), so a node can be completed to a number with
#     sigma(n)/n > T only if sigma(m)/m times the product of the largest possible set of further
#     primes (the consecutive primes that follow, as many as fit in B/m) exceeds T.  This bound
#     is checked with logarithms in O(1) (cumulative sums over the prime table), and since it is
#     monotone in the next prime, it also *ends* the loop over the children;
#   * therefore the primes of a candidate are small; the prime table is extended on demand only.
#
# Congruence shortcuts, all valid for every completion Q (any number of primes):
#
#   * n == 1 (mod L) gives Q == m^(-1) (mod L): a child with no candidate Q <= B/m' in this
#     residue class is dead (this is checked inline, before the child node is created);
#   * forced completion: if few candidates  F + t*S  (S = L or 2L) remain, they are factored
#     directly and fully tested (z_s | n-1 for every prime s, exact sigma);
#   * otherwise the children p <= sqrt(B/m) are expanded and the single-prime completions
#     Q = q > sqrt(B/m) are found directly in the progression  q == m^(-1) (mod L):  such a q needs
#     2^(m-1) == 1 (mod q) (z_q | q-1, so z_q | n-1 iff z_q | m-1), and if m is not above the
#     threshold yet, q < sigma(m) / (T*m - sigma(m)).
#
# The shared upper bound B is lowered to (n - 1) whenever a smaller number is found.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

sub make_record_poulet_finder {

    # Forced cofactor-factoring thresholds
    my $FORCE_BITS  = 64;
    my $FORCE_COUNT = 16;
    my $FORCE_RATIO = 0.75;

    my $TWO  = Rmpz_init_set_ui(2);
    my $ONE  = Rmpz_init_set_ui(1);
    my $NULL = $Math::GMPz::NULL;

    # Shared search bound B (tightened dynamically to best_n - 1 on every hit)
    my $upper_bound     = Rmpz_init();
    my $log_upper_bound = 0.0;
    my $best_n          = Rmpz_init();
    my $best_sigma      = Rmpz_init();
    my $has_best        = 0;

    # Exact rational abundancy threshold: sigma(n) / n > thresh_num / thresh_den
    my ($thresh_num, $thresh_den) = (Rmpz_init(), Rmpz_init());
    my $log_threshold = 0.0;

    # Lazily extended table of odd primes, multiplicative orders ord_p(2), and prefix sums
    my (@primes, @orders, @wieferich_primes);
    my @cum_log_prime     = (0.0);
    my @cum_log_abundancy = (0.0);
    my $sieved_upto       = 2;

    # Reusable GMP scratch registers (never held across recursive calls)
    my ($tmp1, $tmp2, $tmp3, $first_q, $cand_q, $n_minus_1, $cand_n, $mod_rem, $cand_sigma) =
      map { Rmpz_init() } 1 .. 9;
    my ($child_lcm, $child_prod, $child_first_q, $child_max_q, $min_q, $prog_step, $max_q, $ceil_a_over_m, $sqrt_max_q) =
      map { Rmpz_init() } 1 .. 9;

    # Per-depth recursion state (grown on demand; no arbitrary depth-80 ceiling)
    my (@node_prod, @node_sigma, @node_lcm);

    # Complete Wieferich coverage is known below 2^64, which covers all prime-square
    # divisors of n <= 2^128.  Refuse to silently claim completeness beyond that range.
    my $max_complete_n = Rmpz_init_set_str('340282366920938463463374607431768211456', 10);    # 2^128

    my sub mpz_log ($z) {
        my $str = Rmpz_get_str($z, 10);
        my $len = length($str);
        return log($str) if $len <= 15;
        return log(substr($str, 0, 15)) + ($len - 15) * log(10);
    }

    my sub set_upper_bound ($z) {
        Rmpz_set($upper_bound, $z);
        $log_upper_bound = mpz_log($upper_bound);
    }

    my sub record_candidate ($n, $sigma) {
        Rmpz_set($best_n,     $n);
        Rmpz_set($best_sigma, $sigma);
        $has_best = 1;
        Rmpz_sub_ui($tmp1, $n, 1);
        set_upper_bound($tmp1);
    }

    # Do not silently accept a BPSW probable prime above 2^64 as a proven prime.
    # MPU's is_prime is deterministic below 2^64; above it, demand an actual proof.
    my sub z_is_prime ($z) {
        my $n =
            Rmpz_fits_ulong_p($z)
          ? Rmpz_get_ui($z)
          : Rmpz_get_str($z, 10);

        my $test = is_prime($n);
        return 0 if $test == 0;
        return 1 if $test == 2;

        my $proof = is_provable_prime($n);
        return 0 if $proof == 0;
        return 1 if $proof == 2;

        die "Cannot prove primality of single-prime cofactor $n\n";
    }

    # Exact rational inequality: sigma(n) / n > T_num / T_den  <=>  sigma(n) * T_den > T_num * n
    my sub exceeds_threshold ($n, $sigma) {
        Rmpz_mul($tmp2, $sigma, $thresh_den);
        Rmpz_mul($tmp3, $n,     $thresh_num);
        return Rmpz_cmp($tmp2, $tmp3) > 0;
    }

    # Return the largest exponent e >= 1 such that 2^ord_p(2) == 1 (mod p^e).
    # For p^e || n to divide 2^(n-1) - 1, we need ord_{p^e}(2) | (n - 1). Since p | n,
    # p cannot divide ord_{p^e}(2), which holds iff e <= wieferich_exp(p, ord_p(2)).
    my sub wieferich_exp ($p, $z) {
        if ($p < 4294967296) {
            return 1 if powmod(2, $z, $p * $p) != 1;
        }

        my $p_pow = Rmpz_init_set_ui($p);
        my $ord_z = Rmpz_init_set_ui($z);
        my $rem   = Rmpz_init();
        my $exp   = 1;

        while (1) {
            Rmpz_mul_ui($p_pow, $p_pow, $p);
            Rmpz_powm($rem, $TWO, $ord_z, $p_pow);
            last if Rmpz_cmp_ui($rem, 1) != 0;
            ++$exp;
        }

        return $exp;
    }

    my sub extend_prime_table ($limit) {
        return if $limit <= $sieved_upto;

        foreach my $p (@{primes($sieved_upto + 1, $limit)}) {
            push @primes,            $p;
            push @cum_log_prime,     $cum_log_prime[-1] + log($p);
            push @cum_log_abundancy, $cum_log_abundancy[-1] + log(1 + 1 / $p);
        }

        $sieved_upto = $limit;
    }

    my sub ensure_prime_index ($idx) {
        while ($idx >= @primes) {
            extend_prime_table($sieved_upto < 1024 ? 2048 : 2 * $sieved_upto);
        }
    }

    my sub order_at ($idx) {
        return $orders[$idx] //= znorder(2, $primes[$idx]);
    }

    # Upper bound on sum(log(1 + 1/q)) for any set of distinct primes >= primes[start_idx]
    # whose product is at most exp(log_budget). Because log(1 + 1/x) is strictly decreasing,
    # the consecutive smallest primes from start_idx maximize this sum.
    my sub max_log_abundancy_gain ($start_idx, $log_budget) {
        return 0.0 if $log_budget < 0;

        while (1) {
            ensure_prime_index($start_idx);
            last if $cum_log_prime[scalar(@primes)] - $cum_log_prime[$start_idx] > $log_budget + 1e-9;
            extend_prime_table(2 * $sieved_upto);
        }

        # Binary search for the largest count of consecutive primes fitting within log_budget
        my ($lo, $hi) = (0, scalar(@primes) - $start_idx);
        my $base_log = $cum_log_prime[$start_idx];
        while ($lo < $hi) {
            my $mid = ($lo + $hi + 1) >> 1;
            if   ($cum_log_prime[$start_idx + $mid] - $base_log <= $log_budget + 1e-9) { $lo = $mid }
            else                                                                       { $hi = $mid - 1 }
        }

        return $cum_log_abundancy[$start_idx + $lo] - $cum_log_abundancy[$start_idx];
    }

    # Check whether extending m by p = primes[idx] can still reach <= B with sigma(n)/n > T.
    # Monotone in p: once false for primes[idx], it is false for all larger primes.
    my sub is_child_viable ($idx, $log_m, $log_abundancy) {
        my $p          = $primes[$idx];
        my $next_ab    = $log_abundancy + log(1 + 1 / $p);
        my $rem_budget = $log_upper_bound - $log_m - log($p);

        return 0 if $rem_budget < -1e-9;
        return 1 if $next_ab > $log_threshold + 1e-9;

        return ($next_ab + max_log_abundancy_gain($idx + 1, $rem_budget) > $log_threshold - 1e-9) ? 1 : 0;
    }

    # Depth-first search over Poulet numbers n = m * Q in [lower_bound, upper_bound],
    # starting from base multiple (base_m, base_sigma, base_lcm) with wieferich_count prime powers.
    my sub search_from_base ($lower_bound, $base_m, $base_sigma, $base_lcm, $wieferich_count) {
        return if Rmpz_cmp($base_m, $upper_bound) > 0;

        my $has_prime_power = ($wieferich_count > 0) ? 1 : 0;

        # Necessary condition: gcd(n, ord_p(2)) = 1 since L | (n - 1)
        Rmpz_gcd($tmp1, $base_m, $base_lcm);
        return if Rmpz_cmp_ui($tmp1, 1) != 0;

        if (!@node_prod) {
            push @node_prod,  Rmpz_init();
            push @node_sigma, Rmpz_init();
            push @node_lcm,   Rmpz_init();
        }

        Rmpz_set($node_prod[0],  $base_m);
        Rmpz_set($node_sigma[0], $base_sigma);
        Rmpz_set($node_lcm[0],   $base_lcm);

        my $init_log_m  = mpz_log($base_m);
        my $init_log_ab = mpz_log($base_sigma) - $init_log_m;

        my $search = sub ($depth, $start_idx, $log_m, $log_abundancy) {
            while (@node_prod <= $depth + 1) {
                push @node_prod,  Rmpz_init();
                push @node_sigma, Rmpz_init();
                push @node_lcm,   Rmpz_init();
            }

            my $m     = $node_prod[$depth];
            my $sigma = $node_sigma[$depth];
            my $L     = $node_lcm[$depth];

            # Test n = m itself (Q = 1) when m is composite
            if (($has_prime_power || $depth >= 2) && Rmpz_cmp($m, $lower_bound) >= 0) {
                Rmpz_sub_ui($tmp1, $m, 1);
                if (Rmpz_divisible_p($tmp1, $L) && exceeds_threshold($m, $sigma)) {
                    record_candidate($m, $sigma);
                }
            }

            ensure_prime_index($start_idx + 1);
            my $min_prime = $primes[$start_idx];

            Rmpz_fdiv_q($max_q, $upper_bound, $m);
            return if Rmpz_cmp_ui($max_q, $min_prime) < 0;

            # Any product of >= 2 primes <= max_q has its smallest prime <= floor(sqrt(max_q));
            # single-prime completions q > floor(sqrt(max_q)) are scanned directly below.
            Rmpz_sqrt($sqrt_max_q, $max_q);
            my $max_child_prime =
                Rmpz_fits_ulong_p($sqrt_max_q)
              ? Rmpz_get_ui($sqrt_max_q)
              : Rmpz_get_str($sqrt_max_q, 10);

            Rmpz_cdiv_q($ceil_a_over_m, $lower_bound, $m);

            # ---- Forced cofactor completion when few congruence candidates remain ----
            # Since n = m*Q == 1 (mod L) and Q is odd, Q lies in a single arithmetic progression
            # mod L (if L is even) or mod 2L (if L is odd, via CRT with Q == 1 mod 2).
            if (Rmpz_cmp_ui($L, 1) > 0) {
                Rmpz_invert($first_q, $m, $L) or return;

                if (Rmpz_tstbit($L, 0)) {
                    Rmpz_add($first_q, $first_q, $L) if !Rmpz_tstbit($first_q, 0);
                    Rmpz_mul_2exp($prog_step, $L, 1);
                }
                else {
                    Rmpz_set($prog_step, $L);
                }

                Rmpz_set_ui($min_q, $min_prime);
                Rmpz_set($min_q, $ceil_a_over_m) if Rmpz_cmp($ceil_a_over_m, $min_q) > 0;

                if (Rmpz_cmp($first_q, $min_q) < 0) {
                    Rmpz_sub($tmp1, $min_q, $first_q);
                    Rmpz_cdiv_q($tmp1, $tmp1, $prog_step);
                    Rmpz_addmul($first_q, $tmp1, $prog_step);
                }

                return if Rmpz_cmp($first_q, $max_q) > 0;

                if (Rmpz_sizeinbase($max_q, 2) <= $FORCE_BITS) {
                    Rmpz_sub($tmp1, $max_q, $first_q);
                    Rmpz_fdiv_q($tmp1, $tmp1, $prog_step);

                    if (Rmpz_fits_ulong_p($tmp1)) {
                        my $cand_count = Rmpz_get_ui($tmp1) + 1;
                        my $threshold  = $FORCE_COUNT;

                        if ($max_child_prime > $min_prime) {
                            my $est_children = $max_child_prime / log($max_child_prime) - $min_prime / log($min_prime > 2 ? $min_prime : 3);
                            my $by_cost      = $FORCE_RATIO * $est_children;
                            $threshold = $by_cost if $by_cost > $threshold;
                        }

                        if ($cand_count <= $threshold) {
                            Rmpz_set($cand_q, $first_q);

                            while (Rmpz_cmp($cand_q, $max_q) <= 0) {
                                my $q_str =
                                    Rmpz_fits_ulong_p($cand_q)
                                  ? Rmpz_get_ui($cand_q)
                                  : Rmpz_get_str($cand_q, 10);

                                if (is_rough($q_str, $min_prime)) {
                                    my @factors = factor_exp($q_str);
                                    my $valid   = 1;

                                    Rmpz_mul($cand_n, $m, $cand_q);
                                    Rmpz_sub_ui($n_minus_1, $cand_n, 1);
                                    Rmpz_set($cand_sigma, $sigma);

                                    for my $pe (@factors) {
                                        my ($s, $e) = @$pe;
                                        if ($e != 1) { $valid = 0; last }
                                        Rmpz_set_str($tmp3, "$s", 10);
                                        if ($has_prime_power && Rmpz_divisible_p($m, $tmp3)) { $valid = 0; last }
                                        Rmpz_powm($mod_rem, $TWO, $n_minus_1, $tmp3);
                                        if (Rmpz_cmp_ui($mod_rem, 1) != 0) { $valid = 0; last }
                                        Rmpz_add_ui($tmp3, $tmp3, 1);
                                        Rmpz_mul($cand_sigma, $cand_sigma, $tmp3);
                                    }

                                    if ($valid && exceeds_threshold($cand_n, $cand_sigma)) {
                                        record_candidate($cand_n, $cand_sigma);
                                        return;    # Candidates are strictly increasing
                                    }
                                }

                                Rmpz_add($cand_q, $cand_q, $prog_step);
                            }

                            return;
                        }
                    }
                }
            }

            # ---- Branch on child primes p <= floor(sqrt(upper_bound / m)) ----
            my $next_m     = $node_prod[$depth + 1];
            my $next_sigma = $node_sigma[$depth + 1];
            my $next_lcm   = $node_lcm[$depth + 1];

            for (my $idx = $start_idx ; ; ++$idx) {
                ensure_prime_index($idx);
                my $p = $primes[$idx];
                last if $p > $max_child_prime;

                # Monotone abundancy pruning: ends the child loop once threshold is unreachable
                last if !is_child_viable($idx, $log_m, $log_abundancy);

                next if $has_prime_power && Rmpz_divisible_ui_p($m, $p);

                my $z = order_at($idx);
                next if Rmpz_gcd_ui($NULL, $m, $z) != 1;

                Rmpz_lcm_ui($child_lcm, $L, $z);
                next if Rmpz_cmp($child_lcm, $upper_bound) >= 0;

                Rmpz_mul_ui($child_prod, $m, $p);

                # Inline dead-child filter: completions Q' satisfy Q' == (m*p)^(-1) (mod L2).
                # Since L2 >= 2, Q' = 1 is valid iff child_first_q == 1; otherwise Q' >= primes[idx + 1].
                Rmpz_invert($child_first_q, $child_prod, $child_lcm) or next;

                if (Rmpz_cmp_ui($child_first_q, 1) != 0) {
                    Rmpz_fdiv_q($child_max_q, $upper_bound, $child_prod);

                    ensure_prime_index($idx + 1);
                    Rmpz_set_ui($min_q, $primes[$idx + 1]);

                    if (Rmpz_cmp($child_first_q, $min_q) < 0) {
                        Rmpz_sub($tmp1, $min_q, $child_first_q);
                        Rmpz_cdiv_q($tmp1, $tmp1, $child_lcm);
                        Rmpz_addmul($child_first_q, $tmp1, $child_lcm);
                    }

                    next if Rmpz_cmp($child_first_q, $child_max_q) > 0;
                }

                Rmpz_set($next_lcm, $child_lcm);
                Rmpz_set($next_m,   $child_prod);
                Rmpz_mul_ui($next_sigma, $sigma, $p + 1);

                __SUB__->($depth + 1, $idx + 1, $log_m + log($p), $log_abundancy + log(1 + 1 / $p));
            }

            # ---- Scan single-prime completions q > floor(sqrt(upper_bound / m)) ----
            if (Rmpz_cmp_ui($L, 1) > 0) {
                Rmpz_invert($first_q, $m, $L) or return;

                if (Rmpz_tstbit($L, 0)) {
                    Rmpz_add($first_q, $first_q, $L) if !Rmpz_tstbit($first_q, 0);
                    Rmpz_mul_2exp($prog_step, $L, 1);
                }
                else {
                    Rmpz_set($prog_step, $L);
                }

                # Enforce q >= max(floor(sqrt(B/m)) + 1, min_prime, ceil(lower_bound/m))
                Rmpz_add_ui($min_q, $sqrt_max_q, 1);
                Rmpz_set_ui($tmp1, $min_prime);
                Rmpz_set($min_q, $tmp1)          if Rmpz_cmp($tmp1,          $min_q) > 0;
                Rmpz_set($min_q, $ceil_a_over_m) if Rmpz_cmp($ceil_a_over_m, $min_q) > 0;

                if (Rmpz_cmp($first_q, $min_q) < 0) {
                    Rmpz_sub($tmp1, $min_q, $first_q);
                    Rmpz_cdiv_q($tmp1, $tmp1, $prog_step);
                    Rmpz_addmul($first_q, $tmp1, $prog_step);
                }

                Rmpz_fdiv_q($max_q, $upper_bound, $m);
                Rmpz_set($child_max_q, $max_q);

                # If m is still below T_num/T_den, sigma(m)*(q + 1)*T_den > T_num*m*q imposes
                # the strict upper bound q <= floor((sigma(m)*T_den - 1) / (T_num*m - sigma(m)*T_den)).
                Rmpz_mul($tmp1, $sigma, $thresh_den);
                Rmpz_mul($tmp2, $m,     $thresh_num);
                if (Rmpz_cmp($tmp2, $tmp1) > 0) {
                    Rmpz_sub($tmp2, $tmp2, $tmp1);
                    Rmpz_sub_ui($tmp1, $tmp1, 1);
                    Rmpz_fdiv_q($tmp1, $tmp1, $tmp2);
                    Rmpz_set($child_max_q, $tmp1) if Rmpz_cmp($tmp1, $child_max_q) < 0;
                }

                return if Rmpz_cmp($first_q, $child_max_q) > 0;

                # For prime q not dividing m, m*q - 1 = m*(q - 1) + (m - 1), so by Fermat's
                # Little Theorem 2^(m*q - 1) == 1 (mod q) iff 2^(m - 1) == 1 (mod q).
                Rmpz_sub_ui($n_minus_1, $m, 1);

                if (Rmpz_fits_ulong_p($n_minus_1) && Rmpz_fits_ulong_p($child_max_q) && Rmpz_fits_ulong_p($prog_step)) {
                    my ($q_val, $q_end, $step_val, $exp_val) =
                      (Rmpz_get_ui($first_q), Rmpz_get_ui($child_max_q), Rmpz_get_ui($prog_step), Rmpz_get_ui($n_minus_1),);
                    for (; $q_val <= $q_end ; $q_val += $step_val) {
                        if (powmod(2, $exp_val, $q_val) == 1 && is_prime($q_val)) {
                            next if $has_prime_power && Rmpz_divisible_ui_p($m, $q_val);
                            Rmpz_mul_ui($cand_n,     $m,     $q_val);
                            Rmpz_mul_ui($cand_sigma, $sigma, $q_val + 1);
                            if (exceeds_threshold($cand_n, $cand_sigma)) {
                                record_candidate($cand_n, $cand_sigma);
                                last;
                            }
                        }
                    }
                }
                else {
                    Rmpz_set($cand_q, $first_q);
                    while (Rmpz_cmp($cand_q, $child_max_q) <= 0) {
                        Rmpz_powm($mod_rem, $TWO, $n_minus_1, $cand_q);
                        if (   Rmpz_cmp_ui($mod_rem, 1) == 0
                            && !($has_prime_power && Rmpz_divisible_p($m, $cand_q))
                            && z_is_prime($cand_q)) {
                            Rmpz_mul($cand_n, $m, $cand_q);
                            Rmpz_add_ui($tmp3, $cand_q, 1);
                            Rmpz_mul($cand_sigma, $sigma, $tmp3);
                            if (exceeds_threshold($cand_n, $cand_sigma)) {
                                record_candidate($cand_n, $cand_sigma);
                                last;
                            }
                        }
                        Rmpz_add($cand_q, $cand_q, $prog_step);
                    }
                }
            }

            return;
        };

        $search->(0, 0, $init_log_m, $init_log_ab);
    }

    # Search [lower_bound, upper_bound] across squarefree and Wieferich prime-power patterns
    my sub search_interval ($lower_bound) {
        search_from_base($lower_bound, $ONE, $ONE, $ONE, 0);

        my @combos = ([$ONE, $ONE, $ONE, 0]);
        foreach my $w (@wieferich_primes) {
            my ($p, $max_exp, $z) = @$w;
            my @added;
            foreach my $cb (@combos) {
                my ($m0, $s0, $l0, $r) = @$cb;
                my $p_pow = Rmpz_init_set_ui($p);
                my $s_pow = Rmpz_init_set_ui($p + 1);
                for my $e (2 .. $max_exp) {
                    Rmpz_mul_ui($p_pow, $p_pow, $p);
                    Rmpz_add($s_pow, $s_pow, $p_pow);    # sigma(p^e) = 1 + p + ... + p^e
                    my $next_m = Rmpz_init();
                    Rmpz_mul($next_m, $p_pow, $m0);
                    last if Rmpz_cmp($next_m, $upper_bound) > 0;
                    my $next_s = Rmpz_init();
                    Rmpz_mul($next_s, $s_pow, $s0);
                    my $next_l = Rmpz_init_set_ui($z);
                    Rmpz_lcm($next_l, $next_l, $l0);
                    push @added, [$next_m, $next_s, $next_l, $r + 1];
                }
            }
            push @combos, @added;
        }

        shift @combos;    # Squarefree case already searched above
        foreach my $cb (@combos) {
            search_from_base($lower_bound, @$cb);
        }
    }

    # Pre-populate primes < 4096; within the certified range the exhaustive external search
    # below 2^64 establishes that this captures every possible base-2 Wieferich prime.
    extend_prime_table(4096);
    for my $idx (0 .. $#primes) {
        my $exp = wieferich_exp($primes[$idx], order_at($idx));
        push @wieferich_primes, [$primes[$idx], $exp, order_at($idx)] if $exp > 1;
    }

    # Return solver finding the least Poulet number >= start_str with sigma(n)/n > t_num/t_den
    return sub ($t_num, $t_den, $start_str) {
        Rmpz_set_str($thresh_num, "$t_num", 10);
        Rmpz_set_str($thresh_den, "$t_den", 10);
        $log_threshold = mpz_log($thresh_num) - mpz_log($thresh_den);

        my $interval_lo = Rmpz_init_set_str("$start_str", 10);
        my $interval_hi = Rmpz_init();
        die "Start value exceeds the certified n <= 2^128 range\n"
          if Rmpz_cmp($interval_lo, $max_complete_n) > 0;

        Rmpz_mul_2exp($interval_hi, $interval_lo, 1);
        Rmpz_set_ui($interval_hi, 1 << 16) if Rmpz_cmp_ui($interval_hi, 1 << 16) < 0;
        Rmpz_set($interval_hi, $max_complete_n)
          if Rmpz_cmp($interval_hi, $max_complete_n) > 0;

        while (1) {
            set_upper_bound($interval_hi);
            $has_best = 0;

            search_interval($interval_lo);

            return [Rmpz_init_set($best_n), Rmpz_init_set($best_sigma)] if $has_best;

            die "No further record found through 2^128; extend the Wieferich-prime search " . "before searching beyond this certified range\n"
              if Rmpz_cmp($interval_hi, $max_complete_n) == 0;

            # Advance to the next contiguous doubling interval, capped at the certified limit.
            Rmpz_add_ui($interval_lo, $interval_hi, 1);
            Rmpz_mul_2exp($interval_hi, $interval_hi, 1);
            Rmpz_set($interval_hi, $max_complete_n)
              if Rmpz_cmp($interval_hi, $max_complete_n) > 0;
        }
    };
}

sub main {

    my $find_next = make_record_poulet_finder();
    my ($thresh_num, $thresh_den) = ('1', '1');
    my $lower_bound = '1';

    my $g   = Rmpz_init();
    my $num = Rmpz_init();
    my $den = Rmpz_init();

    for (my $i = 1 ; ; ++$i) {
        my ($n, $sigma) = @{$find_next->($thresh_num, $thresh_den, $lower_bound)};

        my $n_str     = Rmpz_get_str($n, 10);
        my $abundancy = Rmpz_get_d($sigma) / Rmpz_get_d($n);
        printf "a($i) = %s    abundancy: %.8f\n", $n_str, $abundancy;

        # Update threshold to sigma(n)/n in lowest terms and continue strictly above n
        Rmpz_gcd($g, $n, $sigma);
        Rmpz_divexact($num, $sigma, $g);
        Rmpz_divexact($den, $n,     $g);
        $thresh_num = Rmpz_get_str($num, 10);
        $thresh_den = Rmpz_get_str($den, 10);

        Rmpz_add_ui($n, $n, 1);
        $lower_bound = Rmpz_get_str($n, 10);
    }
}

main();
