#!/usr/bin/env perl

# Daniel "Trizen" Șuteu
# https://github.com/trizen

# Generate all odd Fibonacci pseudoprimes with exactly k >= 1 distinct
# prime factors in the inclusive range [lo, hi]:
#
#   n = p_1^e_1 * ... * p_k^e_k  (odd, composite, not a perfect square, omega(n) = k)
#   with  gcd(n, 5) = 1  and  Lucas U_{n - kronecker(5, n)}(1, -1) == 0 (mod n).
#
# Safe for 32-bit Perl and 32-bit GMP (ULONG_MAX = 2^32 - 1).
#
# Usage:
#   perl fibonacci_pseudoprimes_in_range_mpz_fast.pl [options] lo hi k
#
# As a library:
#   my $list = generate_fibonacci_pseudoprimes($lo, $hi, $k, %opts);
#
# Options:
#   --force-bits=N    Factor cofactors only when q_max has at most N bits
#                     (default: 64; 0 disables forced completion)
#   --force-count=N   Always factor directly when at most N candidates remain
#                     (default: 16; 0 disables forced completion)
#   --force-ratio=X   Also factor directly when candidates <= X * estimated loop
#                     size (default: 0.75; 0 = use only --force-count)
#   --step-div=N      Factor F_{m - kronecker(5, m)} directly when the terminal
#                     progression has at least N steps and fits in 128 bits
#                     (default: 64; 0 disables)
#   --verbose         Print search statistics to STDERR
#   --help            Show this help
#
# Requires Math::Prime::Util >= 0.74 and Math::GMPz.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

# log2((1 + sqrt(5)) / 2), used to estimate the bit length of Fibonacci numbers F_m
use constant LOG2_PHI => 0.6942419136306173;

# ---------------------------------------------------------------------------
# Small GMP and number-theoretic helpers
# ---------------------------------------------------------------------------

sub z_from_dec ($value) {
    my $z = Rmpz_init();
    Rmpz_set_str($z, "$value", 10);
    return $z;
}

sub z_to_str ($z) {
    return Rmpz_get_str($z, 10);
}

sub parse_uint ($name, $value) {
    die "$name must be a non-negative integer\n"
      if !defined($value) || "$value" !~ /\A\d+\z/;

    my $z = z_from_dec($value);
    die "$name is too large for a native unsigned integer\n"
      if !Rmpz_fits_ulong_p($z);

    return Rmpz_get_ui($z);
}

sub is_prime_mpz ($z) {
    return is_prime(z_to_str($z));
}

# Kronecker symbol (5 / x) = (x / 5) for positive integers x
sub kronecker5_ui ($x) {
    my $r = $x % 5;
    return 0 if $r == 0;
    return ($r == 1 || $r == 4) ? 1 : -1;
}

# Fibonacci rank of apparition z(p): smallest d >= 1 with p | F_d, for odd prime p != 5.
# For every 32-bit prime p < 2^32, p + 1 <= 2^32 - 4, so z(p) always fits in 32-bit UV.
sub fib_znorder ($p) {
    my $kro = kronecker5_ui($p);
    my $z   = $p - $kro;

    my $prev_q = 0;
    foreach my $q (factor($z)) {
        next if $q == $prev_q;
        $prev_q = $q;
        while ($z % $q == 0) {
            my $next_z = int($z / $q);
            my ($u) = lucas_sequence($p, 1, -1, $next_z);
            last if $u != 0;
            $z = $next_z;
        }
    }

    return $z;
}

# ---------------------------------------------------------------------------
# Generate all k-omega odd Fibonacci pseudoprimes in [lo_in, hi_in].
# ---------------------------------------------------------------------------

sub generate_fibonacci_pseudoprimes ($lo_in, $hi_in, $k_in, %opt) {

    die "lo must be a decimal integer\n" if !defined($lo_in) || "$lo_in" !~ /\A[+-]?\d+\z/;
    die "hi must be a decimal integer\n" if !defined($hi_in) || "$hi_in" !~ /\A[+-]?\d+\z/;
    die "k must be an integer >= 1\n"    if !defined($k_in)  || "$k_in"  !~ /\A\d+\z/;

    my $k = parse_uint('k', $k_in);
    die "k must be an integer >= 1\n" if $k < 1;

    my $force_bits  = parse_uint('--force-bits',  $opt{force_bits}  // 64);
    my $force_count = parse_uint('--force-count', $opt{force_count} // 16);
    my $step_div    = parse_uint('--step-div',    $opt{step_div}    // 64);
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $verbose     = $opt{verbose}     // 0;

    die "--force-ratio must be a non-negative number\n"
      if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;

    my $started = time();

    (my $lo_str = "$lo_in") =~ s/\A\+//;
    (my $hi_str = "$hi_in") =~ s/\A\+//;

    my $lo = z_from_dec($lo_str);
    my $hi = z_from_dec($hi_str);

    # Smallest product of two distinct odd primes != 5 is 3 * 7 = 21
    my @results;
    return \@results if Rmpz_cmp($lo, $hi) > 0 || Rmpz_cmp_ui($hi, 21) < 0;

    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;
    my $NULL     = $Math::GMPz::NULL;

    # Odd primes p != 5, their Fibonacci entry points z(p), kronecker(5, p), and
    # Wall-Sun-Sun primes [p, max_exp, z(p), kronecker(5, p)] where p^max_exp || F_{z(p)}.
    my (@all_primes, @all_orders, @all_kros, @wss_primes);
    my $sieved_upto = 2;

    # Statistics
    my ($visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits) = (0) x 6;

    # Shared scratch registers (never passed as arguments to helpers that mutate them)
    my ($tmp, $tmp2, $first_q, $cand_q, $cand_n, $cand_n_minus_kro)                    = map { Rmpz_init() } 1 .. 6;
    my ($req_min_q, $req_max_q)                                                        = map { Rmpz_init() } 1 .. 2;
    my ($tail_m, $tail_lcm, $tail_M2, $tail_hi, $tail_lo, $tail_inv, $tail_res, $step) = map { Rmpz_init() } 1 .. 8;

    # ---- helpers --------------------------------------------------------------

    # Largest e >= 1 with p^e | F_{z(p)}, where z = z(p).
    my sub wss_max_exp ($p, $z) {
        my $pe  = Rmpz_init_set_ui($p);
        my $exp = 1;

        while (1) {
            Rmpz_mul_ui($pe, $pe, $p);
            my ($u) = lucas_sequence(z_to_str($pe), 1, -1, $z);
            last if $u != 0;
            ++$exp;
        }

        return $exp;
    }

    my sub extend_prime_tables ($limit) {
        return if $limit <= $sieved_upto;

        foreach my $p (@{primes($sieved_upto + 1, $limit)}) {
            next if $p == 5;                         # kronecker(5, n) != 0 => gcd(n, 5) = 1
            my $z = fib_znorder($p);
            next if Rmpz_cmp_ui($hi, $z - 1) < 0;    # z | (n - eps) => z <= hi + 1
            my $kro = kronecker5_ui($p);
            push @all_primes, $p;
            push @all_orders, $z;
            push @all_kros,   $kro;
            my $max_exp = wss_max_exp($p, $z);
            push @wss_primes, [$p, $max_exp, $z, $kro] if $max_exp > 1;
        }

        $sieved_upto = $limit;
    }

    # Build prefix[j] = mbase * (product of the j smallest odd primes != 5 coprime to mbase * L0)
    my sub build_prefixes ($mbase, $L0, $count) {
        my @prefix = (Rmpz_init_set($mbase));
        my $p      = 2;
        for my $j (1 .. $count) {
            do {
                $p = next_prime($p);
            } while ($p == 5 || Rmpz_divisible_ui_p($mbase, $p) || Rmpz_divisible_ui_p($L0, $p));
            my $prod = Rmpz_init();
            Rmpz_mul_ui($prod, $prefix[$j - 1], $p);
            return if Rmpz_cmp($prod, $hi) > 0;
            push @prefix, $prod;
        }
        return \@prefix;
    }

    # Terminal prime finder for n = m2 * q where:
    #   eps = kronecker(5, m2) * kronecker(5, q) in {+1, -1},
    #   q == eps * m2^(-1) (mod L2),  q | F_{m2 - kronecker(5, m2)},  min_q <= q <= max_q.
    # Note: $min_q and $max_q are read-only inputs and must never alias $tail_lo / $tail_hi.
    my sub scan_terminal_primes ($m2, $L2, $kro_m2, $min_q, $max_q, $mbase, $m_nontrivial) {

        # All terminal primes q are odd (>= 3)
        Rmpz_set_ui($tail_lo, 3);
        Rmpz_set($tail_lo, $min_q) if Rmpz_cmp($min_q, $tail_lo) > 0;
        Rmpz_set($tail_hi, $max_q);
        return if Rmpz_cmp($tail_lo, $tail_hi) > 0;

        Rmpz_invert($tail_inv, $m2, $L2) or return;

        # M2 = m2 - kronecker(5, m2) > 0; for prime q != 2, 5, q | F_{m2*q - eps} iff q | F_{M2}
        if ($kro_m2 > 0) {
            Rmpz_sub_ui($tail_M2, $m2, 1);
        }
        else {
            Rmpz_add_ui($tail_M2, $m2, 1);
        }

        # (>= 2x optimization) Clamp upper bound using q | F_{M2} when F_{M2} is small
        my $M2_fits  = Rmpz_fits_ulong_p($tail_M2);
        my $M2_ui    = $M2_fits ? Rmpz_get_ui($tail_M2) : 0;
        my $bits_est = $M2_fits ? ($M2_ui * LOG2_PHI)   : 1e9;
        my $hi_bits  = Rmpz_sizeinbase($tail_hi, 2);

        if ($M2_fits && $bits_est <= $hi_bits + 2) {
            Rmpz_fib_ui($tmp2, $M2_ui);
            if (Rmpz_cmp($tmp2, $tail_hi) < 0) {
                Rmpz_set($tail_hi, $tmp2);
                return if Rmpz_cmp($tail_lo, $tail_hi) > 0;
            }
        }

        # (>= 2x optimization) Factor F_{M2} directly when progression has >= step_div steps
        # and F_{M2} fits in 128 bits
        if ($step_div > 0 && $bits_est <= 128) {
            my $total_steps = 0;
            my $has_enough  = 0;

            for my $eps (1, -1) {
                if ($eps == 1) {
                    Rmpz_set($tail_res, $tail_inv);
                }
                else {
                    Rmpz_sub($tail_res, $L2, $tail_inv);
                }

                if (Rmpz_tstbit($L2, 0)) {
                    Rmpz_add($tail_res, $tail_res, $L2) if !Rmpz_tstbit($tail_res, 0);
                    Rmpz_mul_2exp($step, $L2, 1);
                }
                else {
                    next if !Rmpz_tstbit($tail_res, 0);
                    Rmpz_set($step, $L2);
                }

                if (Rmpz_cmp($tail_res, $tail_lo) < 0) {
                    Rmpz_sub($tmp2, $tail_lo, $tail_res);
                    Rmpz_cdiv_q($tmp2, $tmp2, $step);
                    Rmpz_addmul($tail_res, $tmp2, $step);
                }
                next if Rmpz_cmp($tail_res, $tail_hi) > 0;

                Rmpz_sub($tmp2, $tail_hi, $tail_res);
                Rmpz_fdiv_q($tmp2, $tmp2, $step);
                if (!Rmpz_fits_ulong_p($tmp2)) {
                    $has_enough = 1;
                    last;
                }
                $total_steps += Rmpz_get_ui($tmp2) + 1;
                if ($total_steps >= $step_div) {
                    $has_enough = 1;
                    last;
                }
            }

            if ($has_enough) {
                Rmpz_fib_ui($tmp2, $M2_ui);
                my $prev_q = '';
                foreach my $q (factor(z_to_str($tmp2))) {
                    next if "$q" eq $prev_q;
                    $prev_q = "$q";
                    Rmpz_set_str($cand_q, "$q", 10);
                    next if Rmpz_cmp($cand_q, $tail_lo) < 0;
                    last if Rmpz_cmp($cand_q, $tail_hi) > 0;

                    my $r5 = Rmpz_fdiv_ui($cand_q, 5);
                    next if $r5 == 0;
                    next if $m_nontrivial && Rmpz_divisible_p($mbase, $cand_q);

                    my $kro_q = ($r5 == 1 || $r5 == 4) ? 1 : -1;
                    my $eps   = $kro_m2 * $kro_q;

                    Rmpz_mul($cand_n, $m2, $cand_q);
                    if ($eps > 0) {
                        Rmpz_sub_ui($cand_n_minus_kro, $cand_n, 1);
                    }
                    else {
                        Rmpz_add_ui($cand_n_minus_kro, $cand_n, 1);
                    }

                    if (Rmpz_divisible_p($cand_n_minus_kro, $L2)) {
                        ++$terminal_hits;
                        push @results, Rmpz_init_set($cand_n);
                    }
                }
                return;
            }
        }

        my $M2_str = z_to_str($tail_M2);

        # Test both target signs eps = kronecker(5, n) in {+1, -1}
        for my $eps (1, -1) {

            my $req_kro_q = $eps * $kro_m2;

            if ($eps == 1) {
                Rmpz_set($tail_res, $tail_inv);
            }
            else {
                Rmpz_sub($tail_res, $L2, $tail_inv);
            }

            # q is odd: if L2 is odd, force residue odd and advance by 2 * L2
            if (Rmpz_tstbit($L2, 0)) {
                Rmpz_add($tail_res, $tail_res, $L2) if !Rmpz_tstbit($tail_res, 0);
                Rmpz_mul_2exp($step, $L2, 1);
            }
            else {
                next if !Rmpz_tstbit($tail_res, 0);
                Rmpz_set($step, $L2);
            }

            if (Rmpz_cmp($tail_res, $tail_lo) < 0) {
                Rmpz_sub($tmp2, $tail_lo, $tail_res);
                Rmpz_cdiv_q($tmp2, $tmp2, $step);
                Rmpz_addmul($tail_res, $tmp2, $step);
            }
            next if Rmpz_cmp($tail_res, $tail_hi) > 0;

            # When 5 | step, every q in this progression shares the same residue mod 5
            if (Rmpz_divisible_ui_p($step, 5)) {
                my $r5 = Rmpz_fdiv_ui($tail_res, 5);
                next if $r5 == 0;
                my $kro_q = ($r5 == 1 || $r5 == 4) ? 1 : -1;
                next if $kro_q != $req_kro_q;
            }

            # GMP arithmetic progression walk
            while (Rmpz_cmp($tail_res, $tail_hi) <= 0) {
                my $r5 = Rmpz_fdiv_ui($tail_res, 5);
                if ($r5 != 0 && (($r5 == 1 || $r5 == 4) ? 1 : -1) == $req_kro_q) {
                    if (is_prime_mpz($tail_res) && !($m_nontrivial && Rmpz_divisible_p($mbase, $tail_res))) {
                        my ($u) = lucas_sequence(z_to_str($tail_res), 1, -1, $M2_str);
                        if ($u == 0) {
                            ++$terminal_hits;
                            Rmpz_mul($cand_n, $m2, $tail_res);
                            push @results, Rmpz_init_set($cand_n);
                        }
                    }
                }
                Rmpz_add($tail_res, $tail_res, $step);
            }
        }
    }

    # ---- search numbers n = mbase * q in [lo, hi], where mbase = prod w^e ------
    # (r distinct Wall-Sun-Sun primes) and q is a squarefree product of c = k - r
    # odd primes != 5 coprime to mbase * L0.

    my sub search_combo ($mbase, $L0, $r, $kro_mbase, $has_odd_exp) {

        my $c = $k - $r;
        return if $c < 0 || Rmpz_cmp($mbase, $hi) > 0;

        Rmpz_gcd($tmp, $mbase, $L0);
        return if Rmpz_cmp_ui($tmp, 1) != 0;

        my $m_nontrivial = (Rmpz_cmp_ui($mbase, 1) > 0) ? 1 : 0;

        # Case c = 0: all k prime factors are Wall-Sun-Sun prime powers
        # (composite since r >= 1 and e_i >= 2; non-square requires at least one odd exponent)
        if ($c == 0) {
            return if $r == 0 || !$has_odd_exp || Rmpz_cmp($mbase, $lo) < 0;
            if ($kro_mbase > 0) {
                Rmpz_sub_ui($cand_n_minus_kro, $mbase, 1);
            }
            else {
                Rmpz_add_ui($cand_n_minus_kro, $mbase, 1);
            }
            if (Rmpz_divisible_p($cand_n_minus_kro, $L0)) {
                push @results, Rmpz_init_set($mbase);
            }
            return;
        }

        my $prefix = build_prefixes($mbase, $L0, $c) or return;

        my $eff_lo     = Rmpz_init_set($lo);
        my $lo_matters = (Rmpz_cmp($eff_lo, $prefix->[$c]) > 0) ? 1 : 0;
        Rmpz_set($eff_lo, $prefix->[$c]) if !$lo_matters;

        # Case c = 1: single squarefree prime factor q left (requires r >= 1 so n is composite)
        if ($c == 1) {
            return if $r == 0;
            Rmpz_cdiv_q($req_min_q, $eff_lo, $mbase);
            Rmpz_fdiv_q($req_max_q, $hi, $mbase);
            scan_terminal_primes($mbase, $L0, $kro_mbase, $req_min_q, $req_max_q, $mbase, $m_nontrivial);
            return;
        }

        # Case c >= 2: sieve up to the largest non-terminal prime bound
        my $sieve_limit = Rmpz_init_set_ui(3);
        for my $depth (0 .. $c - 2) {
            Rmpz_fdiv_q($tmp, $hi, $prefix->[$depth]);
            Rmpz_root($tmp, $tmp, $c - $depth);
            Rmpz_set($sieve_limit, $tmp) if Rmpz_cmp($tmp, $sieve_limit) > 0;
        }

        die "Range too large\n" if !Rmpz_fits_ulong_p($sieve_limit);
        my $sieve_max = Rmpz_get_ui($sieve_limit);
        extend_prime_tables($sieve_max);

        # Filter candidate primes for this combination; append sentinel at the end
        my (@primes, @orders, @kros);
        for my $idx (0 .. $#all_primes) {
            my $p = $all_primes[$idx];
            last if $p > $sieve_max;
            next if $m_nontrivial && (Rmpz_divisible_ui_p($mbase, $p) || Rmpz_divisible_ui_p($L0, $p));
            push @primes, $p;
            push @orders, $all_orders[$idx];
            push @kros,   $all_kros[$idx];
        }
        push @primes, $sieve_max + 1;
        push @orders, 1;
        push @kros,   1;

        # Per-depth state arrays
        my @prefix_prod  = map { Rmpz_init() } 0 .. $c;
        my @prefix_lcm   = map { Rmpz_init() } 0 .. $c;
        my @max_cofactor = map { Rmpz_init() } 0 .. $c;
        my @min_cofactor = map { Rmpz_init() } 0 .. $c;
        my @lo_cofactor  = map { Rmpz_init() } 0 .. $c;
        Rmpz_set($prefix_prod[0], $mbase);
        Rmpz_set($prefix_lcm[0],  $L0);

        my $inv_m = Rmpz_init();

        # Depth-first search over remaining primes >= $primes[$i0]
        my $dfs = sub ($depth, $i0, $rem, $kro_m) {

            ++$visited_nodes;

            my $m    = $prefix_prod[$depth];
            my $L    = $prefix_lcm[$depth];
            my $qmax = $max_cofactor[$depth];
            my $qmin = $min_cofactor[$depth];
            my $lo_q = $lo_cofactor[$depth];

            Rmpz_fdiv_q($qmax, $hi, $m);

            my $p_min = $primes[$i0];
            Rmpz_root($tmp, $qmax, $rem);
            my $p_max = Rmpz_get_ui($tmp);
            return if $p_min > $p_max;

            # Lower bound on cofactor: product of the next $rem primes
            Rmpz_set_ui($qmin, $p_min);
            for my $offset (1 .. $rem - 1) {
                my $idx = $i0 + $offset;
                $idx = $#primes if $idx > $#primes;
                Rmpz_mul_ui($qmin, $qmin, $primes[$idx]);
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            if ($lo_matters) {
                Rmpz_cdiv_q($lo_q, $eff_lo, $m);
                if (Rmpz_cmp($lo_q, $qmin) > 0) {
                    Rmpz_set($qmin, $lo_q);
                    return if Rmpz_cmp($qmin, $qmax) > 0;
                }
            }

            # ---- (>= 2x optimization) forced completion ----------------------
            # Any completion n = m * q satisfies q == eps * m^(-1) (mod L) for eps = kronecker(5, n).
            if ($force_ok && Rmpz_cmp_ui($L, 1) > 0 && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {

                Rmpz_invert($inv_m, $m, $L)
                  or die "Internal error: modular inverse does not exist\n";

                my $step_is_2L = Rmpz_tstbit($L, 0) ? 1 : 0;
                if ($step_is_2L) {
                    Rmpz_mul_2exp($step, $L, 1);
                }
                else {
                    Rmpz_set($step, $L);
                }

                my @prog;
                my $total_candidates = 0;
                my $overflow         = 0;

                for my $eps (1, -1) {
                    my $fq = Rmpz_init();
                    if ($eps == 1) {
                        Rmpz_set($fq, $inv_m);
                    }
                    else {
                        Rmpz_sub($fq, $L, $inv_m);
                    }

                    if ($step_is_2L) {
                        Rmpz_add($fq, $fq, $L) if !Rmpz_tstbit($fq, 0);
                    }
                    else {
                        next if !Rmpz_tstbit($fq, 0);
                    }

                    if (Rmpz_cmp($fq, $qmin) < 0) {
                        Rmpz_sub($tmp, $qmin, $fq);
                        Rmpz_cdiv_q($tmp, $tmp, $step);
                        Rmpz_addmul($fq, $tmp, $step);
                    }

                    next if Rmpz_cmp($fq, $qmax) > 0;

                    Rmpz_sub($tmp, $qmax, $fq);
                    Rmpz_fdiv_q($tmp, $tmp, $step);
                    if (!Rmpz_fits_ulong_p($tmp)) {
                        $overflow = 1;
                        last;
                    }
                    $total_candidates += Rmpz_get_ui($tmp) + 1;
                    push @prog, [$eps, $fq];
                }

                if (!$overflow) {
                    return if $total_candidates == 0;

                    my $threshold = $force_count;
                    if ($force_ratio > 0) {
                        my $est_primes =
                          $p_max > $p_min
                          ? ($p_max / log($p_max) - $p_min / log($p_min > 2 ? $p_min : 3))
                          : 1;
                        $est_primes = 1 if $est_primes < 1;
                        my $by_cost = $force_ratio * $est_primes;
                        $threshold = $by_cost if $by_cost > $threshold;
                    }

                    if ($total_candidates <= $threshold) {

                        ++$forced_nodes;

                        for my $pr (@prog) {
                            my ($eps, $fq) = @$pr;
                            Rmpz_set($cand_q, $fq);

                            while (Rmpz_cmp($cand_q, $qmax) <= 0) {
                                ++$factorizations;

                                my $q_str = z_to_str($cand_q);

                                if (is_rough($q_str, $p_min) && is_almost_prime($rem, $q_str)) {
                                    my @factors = factor_exp($q_str);
                                    if (@factors == $rem && $factors[0][0] >= $p_min) {
                                        my $valid = 1;
                                        my $kro_q = 1;

                                        for my $pe (@factors) {
                                            my ($s, $e) = @$pe;
                                            if ($e != 1) {
                                                $valid = 0;
                                                last;
                                            }
                                            Rmpz_set_str($tmp, "$s", 10);
                                            my $r5 = Rmpz_fdiv_ui($tmp, 5);
                                            if ($r5 == 0) {
                                                $valid = 0;
                                                last;
                                            }
                                            if ($m_nontrivial && Rmpz_divisible_p($mbase, $tmp)) {
                                                $valid = 0;
                                                last;
                                            }
                                            $kro_q *= ($r5 == 1 || $r5 == 4) ? 1 : -1;
                                        }

                                        if ($valid && $kro_m * $kro_q == $eps) {
                                            Rmpz_mul($cand_n, $m, $cand_q);
                                            if ($eps > 0) {
                                                Rmpz_sub_ui($cand_n_minus_kro, $cand_n, 1);
                                            }
                                            else {
                                                Rmpz_add_ui($cand_n_minus_kro, $cand_n, 1);
                                            }
                                            my $idx_str = z_to_str($cand_n_minus_kro);

                                            for my $pe (@factors) {
                                                my ($u) = lucas_sequence($pe->[0], 1, -1, $idx_str);
                                                if ($u != 0) {
                                                    $valid = 0;
                                                    last;
                                                }
                                            }

                                            push @results, Rmpz_init_set($cand_n) if $valid;
                                        }
                                    }
                                }
                                Rmpz_add($cand_q, $cand_q, $step);
                            }
                        }
                        return;
                    }
                }
            }

            # ---- general recursion (rem > 2) ---------------------------------
            if ($rem > 2) {

                my $next_m   = $prefix_prod[$depth + 1];
                my $next_lcm = $prefix_lcm[$depth + 1];

                for (my $i = $i0 ; ; ++$i) {
                    my $p = $primes[$i];
                    last if $p > $p_max;
                    my $z = $orders[$i];

                    # z(p) must be coprime to m (a prime of m cannot divide both n and n - eps)
                    next if Rmpz_gcd_ui($NULL, $m, $z) != 1;

                    Rmpz_lcm_ui($next_lcm, $L, $z);
                    Rmpz_sub_ui($tmp, $next_lcm, 1);
                    next if Rmpz_cmp($tmp, $hi) > 0;    # L | (n - eps) => L <= n + 1 <= hi + 1

                    Rmpz_mul_ui($next_m, $m, $p);
                    __SUB__->($depth + 1, $i + 1, $rem - 1, $kro_m * $kros[$i]);
                }

                return;
            }

            # ---- tail (rem == 2): loop over p_(k-1) and find terminal prime q ---
            ++$tail_nodes;

            my $i;
            for ($i = $i0 ; ; ++$i) {
                my $p = $primes[$i];
                last if $p > $p_max;
                my $z = $orders[$i];

                next if Rmpz_gcd_ui($NULL, $m, $z) != 1;

                Rmpz_lcm_ui($tail_lcm, $L, $z);
                Rmpz_sub_ui($tmp, $tail_lcm, 1);
                next if Rmpz_cmp($tmp, $hi) > 0;

                Rmpz_mul_ui($tail_m, $m, $p);

                # (>= 2x optimization) Skip primes where neither m2^(-1) nor -m2^(-1) mod L2 <= max_q
                Rmpz_invert($tail_inv, $tail_m, $tail_lcm) or next;
                Rmpz_fdiv_q_ui($req_max_q, $qmax, $p);

                if (Rmpz_cmp($tail_inv, $req_max_q) > 0) {
                    Rmpz_sub($tmp, $tail_lcm, $tail_inv);
                    next if Rmpz_cmp($tmp, $req_max_q) > 0;
                }

                # At least one residue lies inside the window
                Rmpz_set_ui($req_min_q, $p + 2);
                if ($lo_matters) {
                    Rmpz_cdiv_q_ui($tmp, $lo_q, $p);
                    Rmpz_set($req_min_q, $tmp) if Rmpz_cmp($tmp, $req_min_q) > 0;
                }

                scan_terminal_primes($tail_m, $tail_lcm, $kro_m * $kros[$i], $req_min_q, $req_max_q, $mbase, $m_nontrivial);
            }

            $tail_primes += $i - $i0;
            return;
        };

        $dfs->(0, 0, $c, $kro_mbase);
        return;
    }

    # ---- main driver: squarefree run + Wall-Sun-Sun prime-power combinations ----

    my $sqfree_prefix = build_prefixes(Rmpz_init_set_ui(1), Rmpz_init_set_ui(1), $k);
    return \@results if !$sqfree_prefix;

    # Largest possible Wall-Sun-Sun prime w satisfies w^2 * sqfree_prefix[k - 1] <= hi
    Rmpz_fdiv_q($tmp, $hi, $sqfree_prefix->[$k - 1]);
    Rmpz_sqrt($tmp, $tmp);
    die "Range too large\n" if !Rmpz_fits_ulong_p($tmp);
    extend_prime_tables(Rmpz_get_ui($tmp));

    # Build all valid combinations of Wall-Sun-Sun prime powers w^e (e >= 2):
    # [mbase, L0, r, kro_mbase, has_odd_exp]
    my @combos = ([Rmpz_init_set_ui(1), Rmpz_init_set_ui(1), 0, 1, 0]);

    foreach my $w (@wss_primes) {
        my ($p, $max_exp, $z, $kro) = @$w;
        my @added;
        foreach my $cb (@combos) {
            my ($m0, $l0, $r, $kro0, $has_odd0) = @$cb;
            next if $r + 1 > $k;
            for my $e (2 .. $max_exp) {
                my $next_m = Rmpz_init();
                Rmpz_ui_pow_ui($next_m, $p, $e);
                Rmpz_mul($next_m, $next_m, $m0);

                # Prune immediately if even the smallest possible completion exceeds hi
                Rmpz_mul($tmp, $next_m, $sqfree_prefix->[$k - ($r + 1)]);
                last if Rmpz_cmp($tmp, $hi) > 0;

                my $next_l = Rmpz_init_set_ui($z);
                Rmpz_lcm($next_l, $next_l, $l0);

                Rmpz_gcd($tmp, $next_m, $next_l);
                next if Rmpz_cmp_ui($tmp, 1) != 0;

                my $next_kro     = ($e & 1) ? ($kro0 * $kro) : $kro0;
                my $next_has_odd = ($e & 1) ? 1              : $has_odd0;

                push @added, [$next_m, $next_l, $r + 1, $next_kro, $next_has_odd];
            }
        }
        push @combos, @added;
    }

    foreach my $cb (@combos) {
        search_combo(@$cb);
    }

    @results = sort { Rmpz_cmp($a, $b) } @results;

    if ($verbose) {
        my $elapsed = time() - $started;
        printf STDERR "k=%d, sieve=%s, nodes=%d, tails=%d, tail_primes=%d, forced=%d, factorizations=%d, terminal=%d, results=%d, time=%.3f s\n",
          $k, $sieved_upto, $visited_nodes, $tail_nodes, $tail_primes,
          $forced_nodes, $factorizations, $terminal_hits, scalar(@results), $elapsed;
    }

    return \@results;
}

# ---------------------------------------------------------------------------
# Command-line interface and examples
# ---------------------------------------------------------------------------

sub usage ($status = 0) {
    my $fh = $status ? *STDERR : *STDOUT;
    print {$fh} <<'USAGE';
Usage:
  perl fibonacci_pseudoprimes_in_range_mpz_fast.pl [options] lo hi k

Generate all odd Fibonacci pseudoprimes with exactly k >= 1 distinct prime
factors in the inclusive range [lo, hi].

Options:
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when at most N candidates remain (16)
  --force-ratio=X   Also factor directly when candidates <= X * estimated loop
                    size (0.75; 0 = use only --force-count)
  --step-div=N      Factor F_{m - kronecker(5, m)} directly when the terminal
                    progression has at least N steps and fits in 128 bits (64; 0 disables)
  --verbose         Print search statistics to STDERR
  --help            Show this help

With no positional arguments, run default verification examples.
A negative or "+"-prefixed lo must follow "--" (e.g.: ... -- -50 1000 2).
USAGE
    exit $status;
}

my $force_bits  = 128;
my $force_count = 16;
my $force_ratio = 0.75;
my $step_div    = 64;
my $verbose     = 0;
my $help        = 0;

GetOptions(
           'force-bits=s'  => \$force_bits,
           'force-count=s' => \$force_count,
           'force-ratio=s' => \$force_ratio,
           'step-div=s'    => \$step_div,
           'verbose!'      => \$verbose,
           'help|h'        => \$help,
          )
  or usage(2);

usage(0) if $help;

if (!@ARGV) {
    my $upto = powint(10, 8);
    for my $k (1 .. 5) {
        my $list = generate_fibonacci_pseudoprimes(
                                                   1, $upto, $k,
                                                   force_bits  => $force_bits,
                                                   force_count => $force_count,
                                                   force_ratio => $force_ratio,
                                                   step_div    => $step_div,
                                                   verbose     => $verbose,
                                                  );
        say "Odd Fibonacci pseudoprimes <= $upto with $k prime factors: ", scalar(@$list);
    }
}
else {
    usage(2) if @ARGV != 3;
    my ($lo, $hi, $k) = @ARGV;
    my $list = generate_fibonacci_pseudoprimes(
                                               $lo, $hi, $k,
                                               force_bits  => $force_bits,
                                               force_count => $force_count,
                                               force_ratio => $force_ratio,
                                               step_div    => $step_div,
                                               verbose     => $verbose,
                                              );
    say "$k-factor odd Fibonacci pseudoprimes in [$lo, $hi]:";
    say '[', join(', ', map { z_to_str($_) } @$list), ']';
}
