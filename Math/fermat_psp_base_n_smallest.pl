#!/usr/bin/env perl

# Daniel Suteu (with assistance from Google Gemini and Claude AI)
# Date: 11 December 2026
# https://oeis.org/A271874

# OEIS A271874: Smallest base-n Fermat pseudoprime with n distinct prime factors (n >= 2).
#
# Requires: Math::GMPz, Math::Prime::Util, and Math::Prime::Util::GMP.
#
# Algorithm Overview
# ------------------
# 1. Mathematical Criterion:
#    For base b = n >= 2, a composite integer m_total = prod_{i=1..n} p_i^{e_i}
#    with n distinct prime factors (none dividing b) satisfies b^(m_total - 1) == 1
#    (mod m_total) if and only if:
#      (a) For every prime p | m_total, its multiplicative order z_p = ord_p(b)
#          divides m_total - 1, so L = lcm_{p|m_total}(z_p) divides m_total - 1
#          (equivalently, m_total == 1 mod L).
#      (b) For every prime factor with exponent e >= 2, p is a Wieferich prime
#          to base b (b^(p-1) == 1 mod p^2) and e <= e_max(p), where e_max(p)
#          is the largest exponent such that b^(z_p) == 1 (mod p^e).
#
# 2. Geometric Search Windows & Live Bound Tightening:
#    The search starts at the product of the n smallest primes coprime to b and
#    expands the upper bound B geometrically until a solution is found. Whenever
#    a valid pseudoprime cand <= B is discovered, B is immediately tightened to
#    cand - 1 so the remainder of the window only looks for strictly smaller hits.
#
# 3. Wieferich Prime-Power Decomposition:
#    Every solution factors uniquely as wief_part * q, where wief_part is a
#    product of r distinct Wieferich prime powers w^e (e >= 2) and q is a
#    squarefree product of c = n - r distinct primes coprime to wief_part and b.
#    Wieferich primes up to sqrt(B / prefix_{n-1}) are discovered lazily on demand.
#
# 4. Lazy Prime Generation & Branch-and-Bound Search:
#    Eligible primes p (coprime to b, wief_part, and L_0, and satisfying
#    p*(z_p + 1) <= B) are generated on demand via next_prime without precomputing
#    large prime tables. At each recursion depth, subtrees are pruned using:
#      - p^rem <= floor(B / m),
#      - product of the next rem primes <= floor(B / m),
#      - gcd(m, z_p) = 1 (since z_p | m_total - 1 and p | m | m_total), and
#      - lcm(L, z_p) < B.
#
# 5. Modular Progression Completion & Algebraic Tail Shortcuts:
#    - Forced completion: Because m * q == 1 (mod L), valid cofactors lie in
#      the arithmetic progression q = (m^(-1) mod L) + t*L. When q_max fits in
#      128 bits and the progression has few candidates compared to iterating over
#      primes, the progression is scanned directly via roughness/primality tests.
#    - Tail optimization (rem = 2 and rem = 1): For the last two primes p < q,
#      q == (m*p)^(-1) mod lcm(L, z_p) rejects almost all p immediately when the
#      minimum residue exceeds floor(B / (m*p)). When scanning terminal primes q
#      for a fixed multiplier D = mult - 1, if many steps remain and b^D - 1 is
#      at most 192 bits, b^D - 1 is factored directly because b^(mult*q - 1) == 1
#      (mod q) implies q | b^(mult - 1) - 1.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz             qw(:mpz);
use Math::Prime::Util      qw(:all);
use Math::Prime::Util::GMP ();

prime_set_config(bigint => 'Math::GMPz');

# C unsigned long is 32-bit on 32-bit platforms and on 64-bit Windows (LLP64).
use constant {
    ULONG_MAX        => do { Math::GMPz::Rmpz_fits_ulong_p(Math::GMPz::Rmpz_init_set_str(~0, 10)) ? ~0 : 0xffffffff },
    FORCE_MAX_BITS   => 128,
    FORCE_MIN_COUNT  => 16,
    FORCE_COST_RATIO => 0.75,
};

sub smallest_fermat_psp_to_base ($num_factors, $base = 2) {

    my $BASE = Math::GMPz::Rmpz_init_set_str("$base", 10);

    my $best_solution;
    my $win_low     = Rmpz_init_set_ui(4);
    my $upper_bound = Rmpz_init();

    # Cache of Wieferich primes to $BASE: entries are [$prime, $max_exp, $order_mpz].
    # $prime is stored as a native UV when <= ULONG_MAX, or as a Math::GMPz otherwise.
    my @wieferich_primes;
    my $wief_scanned_uv  = 1;
    my $wief_scanned_mpz = undef;

    # Pre-allocated GMP scratch registers shared across helper routines.
    my ($tmp, $tmp2, $tmp3, $rem_mpz, $prime_pow)         = map { Rmpz_init() } 1 .. 5;
    my ($cand_q, $cand_n, $cand_n_minus_1, $powb_minus_1) = map { Rmpz_init() } 1 .. 4;
    my ($first_q, $step_q, $high_q, $low_q)               = map { Rmpz_init() } 1 .. 4;
    my ($child_m, $child_lcm)                             = map { Rmpz_init() } 1 .. 2;

    # Record a valid pseudoprime and tighten the active search ceiling to best - 1.
    my sub record_solution ($cand) {
        return if Rmpz_cmp($cand, $win_low) < 0 || Rmpz_cmp($cand, $upper_bound) > 0;
        if (!defined($best_solution) || Rmpz_cmp($cand, $best_solution) < 0) {
            $best_solution = Rmpz_init_set($cand);
            Rmpz_sub_ui($upper_bound, $best_solution, 1);
        }
    }

    # Modular inverse handling modulus = 1 (where every integer is congruent to 1).
    my sub mod_inverse ($out, $val, $mod) {
        if (Rmpz_cmp_ui($mod, 1) == 0) {
            Rmpz_set_ui($out, 1);
            return 1;
        }
        return Rmpz_invert($out, $val, $mod);
    }

    my sub mpz_is_prime ($z) {
        return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
    }

    # Largest exponent e >= 1 such that b^z == 1 (mod p^e), where z = ord_p(b).
    my sub max_wieferich_exp_uv ($prime, $order) {
        Rmpz_set_ui($prime_pow, $prime);
        my $exp = 1;
        while (1) {
            Rmpz_mul_ui($prime_pow, $prime_pow, $prime);
            Rmpz_powm_ui($rem_mpz, $BASE, $order, $prime_pow);
            return $exp if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            ++$exp;
        }
    }

    my sub max_wieferich_exp_mpz ($prime_mpz, $order_mpz) {
        Rmpz_set($prime_pow, $prime_mpz);
        my $exp = 1;
        while (1) {
            Rmpz_mul($prime_pow, $prime_pow, $prime_mpz);
            Rmpz_powm($rem_mpz, $BASE, $order_mpz, $prime_pow);
            return $exp if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            ++$exp;
        }
    }

    # Lazily scan primes up to $limit_mpz for Wieferich primes to $BASE (e >= 2).
    my sub extend_wieferich_cache ($limit_mpz) {
        my $limit_uv     = Rmpz_fits_ulong_p($limit_mpz) ? Rmpz_get_ui($limit_mpz) : undef;
        my $skip_advance = 0;

        if (!defined $wief_scanned_mpz) {
            return if defined($limit_uv) && $limit_uv <= $wief_scanned_uv;

            while (1) {
                my $np = next_prime($wief_scanned_uv);
                if (!ref($np) && $np <= ULONG_MAX) {
                    last if defined($limit_uv) && $np > $limit_uv;
                    $wief_scanned_uv = $np;

                    my $base_mod_p = Rmpz_fdiv_ui($BASE, $np);
                    next if $base_mod_p == 0;

                    my $is_wief;
                    if ($np <= 65535) {
                        $is_wief = (powmod($base_mod_p, $np - 1, $np * $np) == 1);
                    }
                    else {
                        Rmpz_ui_pow_ui($prime_pow, $np, 2);
                        Rmpz_powm_ui($rem_mpz, $BASE, $np - 1, $prime_pow);
                        $is_wief = (Rmpz_cmp_ui($rem_mpz, 1) == 0);
                    }

                    if ($is_wief) {
                        my $order     = znorder($base_mod_p, $np);
                        my $order_mpz = Rmpz_init_set_ui($order);
                        my $max_exp   = max_wieferich_exp_uv($np, $order);
                        push @wieferich_primes, [$np, $max_exp, $order_mpz] if $max_exp > 1;
                    }
                }
                else {
                    return if defined($limit_uv);
                    Rmpz_set_str($tmp, "$np", 10);
                    return if Rmpz_cmp($tmp, $limit_mpz) > 0;
                    $wief_scanned_mpz = Rmpz_init_set($tmp);
                    $skip_advance     = 1;
                    last;
                }
            }
            return if !defined $wief_scanned_mpz;
        }

        while (1) {
            if ($skip_advance) {
                $skip_advance = 0;
            }
            else {
                my $next_str = Math::Prime::Util::GMP::next_prime(Rmpz_get_str($wief_scanned_mpz, 10));
                Rmpz_set_str($tmp, $next_str, 10);
                last if Rmpz_cmp($tmp, $limit_mpz) > 0;
                Rmpz_set($wief_scanned_mpz, $tmp);
            }

            Rmpz_fdiv_r($rem_mpz, $BASE, $wief_scanned_mpz);
            next if Rmpz_sgn($rem_mpz) == 0;

            Rmpz_mul($prime_pow, $wief_scanned_mpz, $wief_scanned_mpz);
            Rmpz_sub_ui($tmp, $wief_scanned_mpz, 1);
            Rmpz_powm($rem_mpz, $BASE, $tmp, $prime_pow);
            if (Rmpz_cmp_ui($rem_mpz, 1) == 0) {
                my $order_str = Math::Prime::Util::GMP::znorder(
                    Rmpz_get_str($BASE, 10),
                    Rmpz_get_str($wief_scanned_mpz, 10)
                );
                my $order_mpz = Rmpz_init_set_str($order_str, 10);
                my $max_exp   = max_wieferich_exp_mpz($wief_scanned_mpz, $order_mpz);
                push @wieferich_primes, [Rmpz_init_set($wief_scanned_mpz), $max_exp, $order_mpz]
                  if $max_exp > 1;
            }
        }
    }

    # Scan candidates q = start_q + j*step_q <= max_q for the smallest prime q
    # not dividing $wief_part such that b^(mult - 1) == 1 (mod q).
    my sub scan_terminal_progression ($mult, $start_q, $step_q, $max_q, $wief_part, $has_wief_part) {
        Rmpz_sub($tmp2, $max_q, $start_q);
        Rmpz_fdiv_q($tmp2, $tmp2, $step_q);
        my $num_steps = Rmpz_fits_ulong_p($tmp2) ? Rmpz_get_ui($tmp2) + 1 : ULONG_MAX;

        Rmpz_sub_ui($tmp, $mult, 1);    # D = mult - 1

        # When many candidates remain and G = b^D - 1 is at most 192 bits,
        # factor b^D - 1 directly because b^(mult*q - 1) == 1 (mod q) <=> q | b^D - 1.
        if ($num_steps >= 16 && Rmpz_sizeinbase($tmp, 2) <= 22) {
            my $exp_d = Rmpz_get_ui($tmp);
            if ($num_steps > 8 + $exp_d / 30 && $exp_d * (Rmpz_sizeinbase($BASE, 2) - 1) <= 192) {
                Rmpz_pow_ui($powb_minus_1, $BASE, $exp_d);
                Rmpz_sub_ui($powb_minus_1, $powb_minus_1, 1);

                if (Rmpz_sizeinbase($powb_minus_1, 2) <= 192) {
                    return if Rmpz_cmp_ui($powb_minus_1, 1) == 0;

                    my %seen;
                    my @factors = sort { length($a) <=> length($b) || $a cmp $b }
                      grep { !$seen{$_}++ } Math::Prime::Util::GMP::factor(Rmpz_get_str($powb_minus_1, 10));

                    foreach my $factor_str (@factors) {
                        Rmpz_set_str($cand_q, $factor_str, 10);
                        next if Rmpz_cmp($cand_q, $start_q) < 0;
                        last if Rmpz_cmp($cand_q, $max_q) > 0;
                        Rmpz_sub($tmp3, $cand_q, $start_q);
                        next if !Rmpz_divisible_p($tmp3, $step_q);
                        next if $has_wief_part && Rmpz_divisible_p($wief_part, $cand_q);
                        Rmpz_mul($cand_n, $mult, $cand_q);
                        record_solution($cand_n);
                        return;
                    }
                    return;
                }
            }
        }

        # Fast native 32-bit UV walk when bounds fit in unsigned long.
        if (   Rmpz_fits_ulong_p($tmp)
            && Rmpz_fits_ulong_p($max_q)
            && Rmpz_fits_ulong_p($step_q)) {
            my ($q_uv, $max_uv, $step_uv, $exp_uv) =
              (Rmpz_get_ui($start_q), Rmpz_get_ui($max_q), Rmpz_get_ui($step_q), Rmpz_get_ui($tmp));

            for (; $q_uv <= $max_uv ; $q_uv += $step_uv) {
                next if !is_prime($q_uv);
                my $base_mod_q = Rmpz_fdiv_ui($BASE, $q_uv);
                next if $base_mod_q == 0 || powmod($base_mod_q, $exp_uv, $q_uv) != 1;
                next if $has_wief_part && Rmpz_divisible_ui_p($wief_part, $q_uv);
                Rmpz_mul_ui($cand_n, $mult, $q_uv);
                record_solution($cand_n);
                return;
            }
            return;
        }

        # Arbitrary-precision GMP walk.
        Rmpz_set($cand_q, $start_q);
        for (; Rmpz_cmp($cand_q, $max_q) <= 0 ; Rmpz_add($cand_q, $cand_q, $step_q)) {
            next if !mpz_is_prime($cand_q);
            Rmpz_powm($rem_mpz, $BASE, $tmp, $cand_q);
            next if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            next if $has_wief_part && Rmpz_divisible_p($wief_part, $cand_q);
            Rmpz_mul($cand_n, $mult, $cand_q);
            record_solution($cand_n);
            return;
        }
    }

    # Search all numbers cand = wief_part * q in [floor_bound, upper_bound], where
    # wief_part has num_wief_factors distinct Wieferich prime powers (e >= 2) and
    # q is a squarefree product of c = num_factors - num_wief_factors primes.
    my sub search_with_wieferich_base ($floor_bound, $wief_part, $wief_lcm, $num_wief_factors) {
        my $rem_factors = $num_factors - $num_wief_factors;
        return if $rem_factors < 0 || Rmpz_cmp($wief_part, $upper_bound) > 0;

        # wief_lcm divides cand - 1 and wief_part divides cand, so they must be coprime.
        Rmpz_gcd($tmp, $wief_part, $wief_lcm);
        return if Rmpz_cmp_ui($tmp, 1) != 0;

        # All distinct prime factors are already supplied by Wieferich prime powers.
        if ($rem_factors == 0) {
            record_solution($wief_part);
            return;
        }

        my $has_wief_part = (Rmpz_cmp_ui($wief_part, 1) > 0) ? 1 : 0;

        # Exactly one squarefree prime factor q remains: cand = wief_part * q.
        if ($rem_factors == 1) {
            my ($qmax, $qmin, $ceil_q) = ($tmp, $tmp2, $tmp3);

            Rmpz_fdiv_q($qmax, $upper_bound, $wief_part);
            Rmpz_set_ui($qmin, 2);
            if (Rmpz_cmp($floor_bound, $wief_part) > 0) {
                Rmpz_cdiv_q($ceil_q, $floor_bound, $wief_part);
                Rmpz_set($qmin, $ceil_q) if Rmpz_cmp($ceil_q, $qmin) > 0;
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            mod_inverse($first_q, $wief_part, $wief_lcm) or return;
            return if Rmpz_cmp($first_q, $qmax) > 0;

            # Handle q = 2 separately when base is odd, then step through odd candidates q >= 3.
            if (Rmpz_cmp_ui($first_q, 2) == 0 && Rmpz_cmp_ui($qmin, 2) <= 0) {
                if (!Rmpz_divisible_ui_p($BASE, 2) && !Rmpz_divisible_ui_p($wief_part, 2)) {
                    Rmpz_mul_ui($cand_n, $wief_part, 2);
                    record_solution($cand_n);
                    return;
                }
            }

            Rmpz_set_ui($qmin, 3) if Rmpz_cmp_ui($qmin, 3) < 0;

            if (Rmpz_tstbit($wief_lcm, 0)) {
                Rmpz_add($first_q, $first_q, $wief_lcm) if !Rmpz_tstbit($first_q, 0);
                Rmpz_mul_2exp($step_q, $wief_lcm, 1);
            }
            else {
                Rmpz_set($step_q, $wief_lcm);
            }

            if (Rmpz_cmp($first_q, $qmin) < 0) {
                Rmpz_sub($tmp3, $qmin, $first_q);
                Rmpz_cdiv_q($tmp3, $tmp3, $step_q);
                Rmpz_addmul($first_q, $tmp3, $step_q);
            }
            return if Rmpz_cmp($first_q, $qmax) > 0;

            scan_terminal_progression($wief_part, $first_q, $step_q, $qmax, $wief_part, $has_wief_part);
            return;
        }

        # rem_factors >= 2: lazily generate eligible primes p (coprime to base) and their orders z_p.
        my (@primes, @orders);
        my $cur_prime_uv      = 1;
        my $cur_prime_mpz     = undef;
        my $next_prime_mpz    = Rmpz_init();
        my $primes_exhausted  = 0;
        my $max_prime_allowed = undef;

        my sub ensure_prime ($idx, $cap_uv = undef, $cap_mpz = undef) {
            return 1 if $idx <= $#primes;
            return 0 if $primes_exhausted;

            while ($#primes < $idx) {
                if (!defined $cur_prime_mpz) {
                    my $np = next_prime($cur_prime_uv);
                    if (!ref($np) && $np <= ULONG_MAX) {
                        return 0 if defined($cap_uv) && $np > $cap_uv;
                        if (defined $cap_mpz) {
                            Rmpz_set_ui($tmp, $np);
                            if (Rmpz_cmp($tmp, $cap_mpz) > 0) {
                                $primes_exhausted = 1
                                  if defined($max_prime_allowed) && $cap_mpz == $max_prime_allowed;
                                return 0;
                            }
                        }
                        $cur_prime_uv = $np;

                        next if Rmpz_divisible_ui_p($BASE, $cur_prime_uv);
                        next
                          if $has_wief_part
                          && ( Rmpz_divisible_ui_p($wief_part, $cur_prime_uv)
                            || Rmpz_divisible_ui_p($wief_lcm, $cur_prime_uv));

                        my $base_mod_p = Rmpz_fdiv_ui($BASE, $cur_prime_uv);
                        my $order_uv   = znorder($base_mod_p, $cur_prime_uv);
                        my $order_mpz  = Rmpz_init_set_ui($order_uv);

                        # Since cand/p == 1 (mod z_p) and cand/p > 1, we must have cand >= p*(z_p + 1).
                        Rmpz_add_ui($tmp, $order_mpz, 1);
                        Rmpz_mul_ui($tmp, $tmp, $cur_prime_uv);
                        next if Rmpz_cmp($tmp, $upper_bound) > 0;

                        push @primes, $cur_prime_uv;
                        push @orders, $order_mpz;
                        next;
                    }
                    else {
                        return 0 if defined($cap_uv);
                        Rmpz_set_str($next_prime_mpz, "$np", 10);
                        if (defined $cap_mpz && Rmpz_cmp($next_prime_mpz, $cap_mpz) > 0) {
                            $primes_exhausted = 1
                              if defined($max_prime_allowed) && $cap_mpz == $max_prime_allowed;
                            return 0;
                        }
                        $cur_prime_mpz = Rmpz_init_set($next_prime_mpz);
                    }
                }
                else {
                    my $next_str = Math::Prime::Util::GMP::next_prime(Rmpz_get_str($cur_prime_mpz, 10));
                    Rmpz_set_str($next_prime_mpz, $next_str, 10);
                    return 0 if defined($cap_uv);
                    if (defined $cap_mpz && Rmpz_cmp($next_prime_mpz, $cap_mpz) > 0) {
                        $primes_exhausted = 1
                          if defined($max_prime_allowed) && $cap_mpz == $max_prime_allowed;
                        return 0;
                    }
                    Rmpz_set($cur_prime_mpz, $next_prime_mpz);
                }

                next if Rmpz_divisible_p($BASE, $cur_prime_mpz);
                next
                  if $has_wief_part
                  && (Rmpz_divisible_p($wief_part, $cur_prime_mpz) || Rmpz_divisible_p($wief_lcm, $cur_prime_mpz));

                my $order_str = Math::Prime::Util::GMP::znorder(
                    Rmpz_get_str($BASE, 10),
                    Rmpz_get_str($cur_prime_mpz, 10)
                );
                my $order_mpz = Rmpz_init_set_str($order_str, 10);

                Rmpz_add_ui($tmp, $order_mpz, 1);
                Rmpz_mul($tmp, $tmp, $cur_prime_mpz);
                next if Rmpz_cmp($tmp, $upper_bound) > 0;

                push @primes, Rmpz_init_set($cur_prime_mpz);
                push @orders, $order_mpz;
            }

            return 1;
        }

        # prefix_prod[j] = wief_part * (product of the j smallest eligible primes).
        my @prefix_prod = (Rmpz_init_set($wief_part));
        for my $j (1 .. $rem_factors) {
            Rmpz_fdiv_q($tmp, $upper_bound, $prefix_prod[$j - 1]);
            my $ok =
                Rmpz_fits_ulong_p($tmp)
              ? ensure_prime($j - 1, Rmpz_get_ui($tmp), undef)
              : ensure_prime($j - 1, undef,             $tmp);
            return if !$ok;

            my $prod = Rmpz_init();
            my $pj   = $primes[$j - 1];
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

        # Global upper bound for any non-terminal prime factor.
        $max_prime_allowed = Rmpz_init_set_ui(2);
        for my $depth (0 .. $rem_factors - 2) {
            Rmpz_fdiv_q($tmp, $upper_bound, $prefix_prod[$depth]);
            Rmpz_root($tmp, $tmp, $rem_factors - $depth);
            Rmpz_set($max_prime_allowed, $tmp) if Rmpz_cmp($tmp, $max_prime_allowed) > 0;
        }
        my $max_prime_uv = Rmpz_fits_ulong_p($max_prime_allowed) ? Rmpz_get_ui($max_prime_allowed) : undef;

        # Per-depth recursion state.
        my @partial_m   = map { Rmpz_init() } 0 .. $rem_factors;
        my @partial_lcm = map { Rmpz_init() } 0 .. $rem_factors;
        my @depth_qmax  = map { Rmpz_init() } 0 .. $rem_factors;
        my @depth_qmin  = map { Rmpz_init() } 0 .. $rem_factors;
        my @depth_ceil  = map { Rmpz_init() } 0 .. $rem_factors;
        Rmpz_set($partial_m[0],   $wief_part);
        Rmpz_set($partial_lcm[0], $wief_lcm);

        my $search_subtree = sub ($depth, $start_idx, $factors_left) {
            my $m    = $partial_m[$depth];
            my $L    = $partial_lcm[$depth];
            my $qmax = $depth_qmax[$depth];
            my $qmin = $depth_qmin[$depth];
            my $ceil = $depth_ceil[$depth];

            Rmpz_fdiv_q($qmax, $upper_bound, $m);

            # Next prime p satisfies p^factors_left <= qmax.
            Rmpz_root($tmp, $qmax, $factors_left);
            my $hi_mpz = Rmpz_init_set($tmp);
            my $hi_uv  = Rmpz_fits_ulong_p($hi_mpz) ? Rmpz_get_ui($hi_mpz) : undef;

            return if !ensure_prime($start_idx, $hi_uv, $hi_mpz);
            my $lo = $primes[$start_idx];
            return if (!ref($lo) ? (defined($hi_uv) && $lo > $hi_uv) : (Rmpz_cmp($lo, $hi_mpz) > 0));

            # Lower bound on cofactor q: product of the next factors_left primes.
            if (!ref($lo)) {
                Rmpz_set_ui($qmin, $lo);
            }
            else {
                Rmpz_set($qmin, $lo);
            }
            for my $offset (1 .. $factors_left - 1) {
                my $idx = $start_idx + $offset;
                if (ensure_prime($idx, $max_prime_uv, $max_prime_allowed)) {
                    my $pk = $primes[$idx];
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

            # Forced completion: since m*q == 1 (mod L), candidates follow q = first_q + t*L.
            # When qmax <= 128 bits and the progression has fewer candidates than the estimated
            # prime loop cost, factor/test the progression directly.
            if (Rmpz_cmp_ui($L, 1) > 0) {
                Rmpz_invert($first_q, $m, $L) or die "Modular inverse does not exist\n";

                if (Rmpz_cmp($first_q, $qmin) < 0) {
                    Rmpz_sub($tmp, $qmin, $first_q);
                    Rmpz_cdiv_q($tmp, $tmp, $L);
                    Rmpz_addmul($first_q, $tmp, $L);
                }
                return if Rmpz_cmp($first_q, $qmax) > 0;

                Rmpz_sub($tmp, $qmax, $first_q);
                Rmpz_fdiv_q($tmp, $tmp, $L);

                if (Rmpz_fits_slong_p($tmp) && Rmpz_sizeinbase($qmax, 2) <= FORCE_MAX_BITS) {
                    my $cand_count = Rmpz_get_ui($tmp) + 1;

                    my $lo_val = !ref($lo)       ? $lo    : Rmpz_get_d($lo);
                    my $hi_val = defined($hi_uv) ? $hi_uv : Rmpz_get_d($hi_mpz);
                    my $est_primes =
                      $hi_val > $lo_val
                      ? ($hi_val / log($hi_val) - $lo_val / log($lo_val > 2 ? $lo_val : 3))
                      : 1;
                    $est_primes = 1 if $est_primes < 1;

                    my $threshold = FORCE_COST_RATIO * $est_primes;
                    $threshold = FORCE_MIN_COUNT if $threshold < FORCE_MIN_COUNT;

                    if ($cand_count <= $threshold) {
                        Rmpz_set($cand_q, $first_q);
                        my $lo_str = !ref($lo) ? $lo : Rmpz_get_str($lo, 10);

                        while (Rmpz_cmp($cand_q, $qmax) <= 0) {
                            my $q_str = Rmpz_fits_ulong_p($cand_q) ? Rmpz_get_ui($cand_q) : Rmpz_get_str($cand_q, 10);

                            if (is_rough($q_str, $lo_str)) {
                                Rmpz_mul($cand_n, $m, $cand_q);
                                Rmpz_sub_ui($cand_n_minus_1, $cand_n, 1);

                                Rmpz_powm($rem_mpz, $BASE, $cand_n_minus_1, $cand_n);
                                if (Rmpz_cmp_ui($rem_mpz, 1) == 0 && is_almost_prime($factors_left, $q_str)) {
                                    my @pf = factor_exp($q_str);
                                    if (@pf == $factors_left) {
                                        my $coprime_ok = 1;
                                        if ($has_wief_part) {
                                            for my $pe (@pf) {
                                                Rmpz_set_str($tmp3, "$pe->[0]", 10);
                                                if (Rmpz_divisible_p($wief_part, $tmp3)) {
                                                    $coprime_ok = 0;
                                                    last;
                                                }
                                            }
                                        }
                                        if ($coprime_ok) {
                                            record_solution($cand_n);
                                            return;    # Increasing q guarantees the first hit is minimal.
                                        }
                                    }
                                }
                            }
                            Rmpz_add($cand_q, $cand_q, $L);
                        }
                        return;
                    }
                }
            }

            # Standard recursive branching when more than two primes remain.
            if ($factors_left > 2) {
                my $next_m   = $partial_m[$depth + 1];
                my $next_lcm = $partial_lcm[$depth + 1];

                for (my $i = $start_idx ; ; ++$i) {
                    last if !ensure_prime($i, $hi_uv, $hi_mpz);
                    my $p = $primes[$i];
                    last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_mpz) > 0));
                    my $z_mpz = $orders[$i];

                    Rmpz_gcd($tmp, $m, $z_mpz);
                    next if Rmpz_cmp_ui($tmp, 1) != 0;

                    Rmpz_lcm($next_lcm, $L, $z_mpz);
                    next if Rmpz_cmp($next_lcm, $upper_bound) >= 0;

                    if (!ref($p)) {
                        Rmpz_mul_ui($next_m, $m, $p);
                    }
                    else {
                        Rmpz_mul($next_m, $m, $p);
                    }
                    __SUB__->($depth + 1, $i + 1, $factors_left - 1);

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

            # Specialized tail (factors_left == 2): iterate over p and solve for terminal q > p.
            for (my $i = $start_idx ; ; ++$i) {
                last if !ensure_prime($i, $hi_uv, $hi_mpz);
                my $p = $primes[$i];
                last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_mpz) > 0));

                Rmpz_lcm($child_lcm, $L, $orders[$i]);
                if (!ref($p)) {
                    Rmpz_mul_ui($child_m, $m, $p);
                }
                else {
                    Rmpz_mul($child_m, $m, $p);
                }

                # Inverse exists iff gcd(m, z_p) == 1.
                mod_inverse($first_q, $child_m, $child_lcm) or next;

                if (!ref($p)) {
                    Rmpz_fdiv_q_ui($high_q, $qmax, $p);
                }
                else {
                    Rmpz_fdiv_q($high_q, $qmax, $p);
                }
                next if Rmpz_cmp($first_q, $high_q) > 0;

                if (Rmpz_tstbit($child_lcm, 0)) {
                    Rmpz_add($first_q, $first_q, $child_lcm) if !Rmpz_tstbit($first_q, 0);
                    Rmpz_mul_2exp($step_q, $child_lcm, 1);
                }
                else {
                    Rmpz_set($step_q, $child_lcm);
                }

                if (!ref($p)) {
                    Rmpz_set_ui($low_q, $p);
                    Rmpz_add_ui($low_q, $low_q, 1);
                }
                else {
                    Rmpz_add_ui($low_q, $p, 1);
                }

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

                scan_terminal_progression($child_m, $first_q, $step_q, $high_q, $wief_part, $has_wief_part);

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

    # min_coprime_primorial[j] = product of the j smallest primes not dividing base.
    my @min_coprime_primorial = (Rmpz_init_set_ui(1));
    {
        my $p_uv  = 1;
        my $p_mpz = undef;
        for my $j (1 .. $num_factors) {
            my $prod = Rmpz_init();
            while (1) {
                if (!defined $p_mpz) {
                    my $np = next_prime($p_uv);
                    if (!ref($np) && $np <= ULONG_MAX) {
                        $p_uv = $np;
                        next if Rmpz_divisible_ui_p($BASE, $p_uv);
                        Rmpz_mul_ui($prod, $min_coprime_primorial[$j - 1], $p_uv);
                        last;
                    }
                    else {
                        $p_mpz = Rmpz_init_set_str("$np", 10);
                        next if Rmpz_divisible_p($BASE, $p_mpz);
                        Rmpz_mul($prod, $min_coprime_primorial[$j - 1], $p_mpz);
                        last;
                    }
                }
                else {
                    Rmpz_set_str($p_mpz, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_mpz, 10)), 10);
                    next if Rmpz_divisible_p($BASE, $p_mpz);
                    Rmpz_mul($prod, $min_coprime_primorial[$j - 1], $p_mpz);
                    last;
                }
            }
            push @min_coprime_primorial, $prod;
        }
    }

    Rmpz_set($win_low, $min_coprime_primorial[$num_factors]);

    my $win_high = Rmpz_init_set($win_low);
    Rmpz_mul_ui($win_high, $win_high, 64);
    Rmpz_set_ui($win_high, 10_000) if Rmpz_cmp_ui($win_high, 10_000) < 0;

    my $one        = Rmpz_init_set_ui(1);
    my $wief_limit = Rmpz_init();

    while (!defined $best_solution) {
        Rmpz_set($upper_bound, $win_high);

        # Any Wieferich prime factor w^e (e >= 2) must satisfy w^2 * min_coprime_primorial[n - 1] <= B.
        Rmpz_fdiv_q($wief_limit, $upper_bound, $min_coprime_primorial[$num_factors - 1]);
        Rmpz_sqrt($wief_limit, $wief_limit);
        extend_wieferich_cache($wief_limit);

        # Case 1: Squarefree candidates (r = 0 Wieferich prime powers).
        search_with_wieferich_base($win_low, $one, $one, 0);

        # Case 2: Candidates divisible by one or more Wieferich prime powers w^e (e >= 2).
        my @wief_combos = ([$one, $one, 0]);
        foreach my $w (@wieferich_primes) {
            my ($prime, $max_exp, $order_mpz) = @$w;
            my @extended;
            foreach my $combo (@wief_combos) {
                my ($base_m, $base_lcm, $num_wief) = @$combo;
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
                    push @extended, [$next_m, $next_lcm, $num_wief + 1];
                }
            }
            push @wief_combos, @extended;
        }

        shift @wief_combos;    # Skip the r = 0 squarefree combination already searched.
        foreach my $combo (@wief_combos) {
            search_with_wieferich_base($win_low, @$combo);
        }

        last if defined $best_solution;

        Rmpz_add_ui($win_low, $win_high, 1);
        Rmpz_mul_ui($win_high, $win_high, 8);
    }

    return $best_solution;
}

for my $n (2 .. 16) {
    say "A271874($n) = ", smallest_fermat_psp_to_base($n, $n);
}

__END__
A271874(2) = 341
A271874(3) = 286
A271874(4) = 11305
A271874(5) = 2203201
A271874(6) = 12306385
A271874(7) = 9073150801
A271874(8) = 3958035081
A271874(9) = 2539184851126
A271874(10) = 152064312120721
A271874(11) = 10963650080564545
A271874(12) = 378958695265110961
A271874(13) = 1035551157050957605345
A271874(14) = 57044715596229144811105
A271874(15) = 6149883077429715389052001
A271874(16) = 426634466310819456228926101
