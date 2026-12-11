#!/usr/bin/env perl

# Daniel Suteu (with assistance from Claude and OpenAI GPT)
# Optimized translation of my older PARI/GP program.
# Date: 11 December 2026
# https://oeis.org/A361256

# Compute terms of OEIS A361256: Smallest base-n strong Fermat pseudoprime
# with n distinct prime factors (for n >= 2).
#
# Requires Math::Prime::Util >= 0.74, Math::Prime::Util::GMP, and Math::GMPz.
#
# Algorithm Overview
# ------------------
# 1. Strong Pseudoprime Criterion:
#    Let z_p = ord_p(b) be the multiplicative order of base b modulo an odd
#    prime p, and let t(p) = v_2(z_p) be the 2-adic valuation of z_p.
#    An integer n > 1 is a strong Fermat pseudoprime to base b if and only if:
#      (a) z_p | (n - 1) for every prime p | n,
#      (b) t(p) = t is constant across all primes p | n (defining "class" t), and
#      (c) for any prime power p^e || n with e >= 2, b^(z_p) == 1 (mod p^e),
#          which only occurs for Wieferich primes p to base b.
#
# 2. Geometric Search Windows & Class Partitioning:
#    Starting from the trivial lower bound (the product of the k smallest odd
#    primes coprime to b), the upper bound B grows geometrically by a factor of 8
#    until a solution is found, then tightens dynamically to (best - 1).
#    Within each window [A, B], the search iterates over each valid 2-adic class
#    t (where t * k < bit_length(B)).
#
# 3. Wieferich Prime Powers & Recursive Prefix Construction:
#    Primes up to sqrt(B / prefix0[k-1]) are scanned on demand for Wieferich
#    primes to base b. All valid products mbase = prod(w^e) of Wieferich prime
#    powers in class t are enumerated, leaving c = k - r distinct squarefree
#    primes of class t to be chosen coprime to mbase * L0 (where L0 = lcm(z_w)).
#    Primes of class t are generated lazily and pruned using lower-bound
#    prefix products and the bound p * (z_p + 1) <= B.
#
# 4. Forced Completion & Tail Prime Optimization:
#    - When few candidates remain in the progression q == m^(-1) (mod L) and
#      q_max fits within FORCE_BITS bits, candidates are tested directly using
#      roughness, Fermat pseudoprimality, and k-almost-prime filters before factoring.
#    - At depth rem == 2 (two primes p < q remaining), q is constrained to an
#      arithmetic progression modulo L2 (or 2*L2 when L2 is odd). When the step
#      count is large and D = m*p - 1 is small, candidates are extracted directly
#      from the prime factors of b^D - 1 rather than walking the progression.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Math::GMPz             qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);
use Math::Prime::Util::GMP ();

prime_set_config(bigint => 'Math::GMPz');

use constant {
              ULONG_MAX   => do { Math::GMPz::Rmpz_fits_ulong_p(Math::GMPz::Rmpz_init_set_str(~0, 10)) ? ~0 : 0xffffffff },
              FORCE_BITS  => 128,     # Max bit-length of q_max for forced candidate factoring
              FORCE_COUNT => 16,      # Always factor directly when at most this many candidates remain
              FORCE_RATIO => 0.75,    # Factor directly when candidates <= ratio * estimated prime loop size
             };

# Return the smallest strong pseudoprime to $base >= 2 with exactly $k >= 1
# distinct prime factors as a Math::GMPz object.
sub smallest_strong_fermat_psp_to_base ($k, $base = 2) {

    $base = Math::GMPz::Rmpz_init_set_str("$base", 10);

    die "k must be >= 1\n"    if $k < 1;
    die "Base must be >= 2\n" if Rmpz_cmp_ui($base, 2) < 0;

    # Search state
    my $best;                                # Smallest Math::GMPz solution found so far
    my $window_low = Rmpz_init_set_ui(9);    # Lower bound of the current search window
    my $live_upper = Rmpz_init();            # Active upper bound (tightened to $best - 1 on hit)

    # @wieferich_primes entries: [$prime, $max_exp, $ord_z, $class_t]
    # $prime is stored as a native UV if <= ULONG_MAX, or a Math::GMPz otherwise.
    my @wieferich_primes;
    my $wief_checked_uv  = 2;
    my $wief_checked_mpz = undef;

    # Active class filter: v_2(ord_p(b)) == t is tested via b^((p-1) >> (v_2(p-1) - ce)) == cr (mod p)
    my ($class_exp, $class_res) = (0, 1);

    # Reusable scratch registers (partitioned by call depth to prevent aliasing)
    my ($tmp, $tmp2, $tmp3, $cand_start, $cand_q, $cand_n, $cand_n_minus_1) = map { Rmpz_init() } 1 .. 7;
    my ($rem_mpz, $cls_tmp1, $cls_tmp2, $prime_pow)                         = map { Rmpz_init() } 1 .. 4;
    my ($tail_lcm, $tail_m, $tail_hi, $tail_lo, $prog_start, $prog_step)    = map { Rmpz_init() } 1 .. 6;
    my ($emit_n, $scan_exp, $scan_steps, $scan_q, $scan_diff, $g_poly)      = map { Rmpz_init() } 1 .. 6;

    # ---- Helper closures ----------------------------------------------------

    my sub record ($candidate) {
        return if Rmpz_cmp($candidate, $window_low) < 0 || Rmpz_cmp($candidate, $live_upper) > 0;
        if (!defined($best) || Rmpz_cmp($candidate, $best) < 0) {
            $best = Rmpz_init_set($candidate);
            Rmpz_sub_ui($live_upper, $best, 1);
        }
    }

    my sub inv_mod ($rop, $a, $mod) {
        if (Rmpz_cmp_ui($mod, 1) == 0) {
            Rmpz_set_ui($rop, 1);
            return 1;
        }
        return Rmpz_invert($rop, $a, $mod);
    }

    my sub mpz_is_prime ($z) {
        return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
    }

    # Test whether v_2(ord_p(b)) == t for an odd native UV prime p <= ULONG_MAX
    my sub class_ok_uv ($p) {
        my $two_val = valuation($p - 1, 2);
        return 0 if $two_val <= $class_exp;
        my $b_mod_p = Rmpz_fdiv_ui($base, $p);
        return 0 if $b_mod_p == 0;
        my $res = powmod($b_mod_p, ($p - 1) >> ($two_val - $class_exp), $p);
        return $class_res == 1 ? ($res == 1) : ($res == $p - 1);
    }

    # Test whether v_2(ord_p(b)) == t for an odd Math::GMPz prime
    my sub class_ok_mpz ($prime_z) {
        Rmpz_sub_ui($cls_tmp1, $prime_z, 1);
        my $two_val = Rmpz_scan1($cls_tmp1, 0);
        return 0 if $two_val <= $class_exp;
        Rmpz_fdiv_r($cls_tmp2, $base, $prime_z);
        return 0 if Rmpz_sgn($cls_tmp2) == 0;

        Rmpz_fdiv_q_2exp($cls_tmp1, $cls_tmp1, $two_val - $class_exp);
        Rmpz_powm($cls_tmp2, $base, $cls_tmp1, $prime_z);

        return Rmpz_cmp_ui($cls_tmp2, 1) == 0 if $class_res == 1;
        Rmpz_add_ui($cls_tmp2, $cls_tmp2, 1);
        return Rmpz_cmp($cls_tmp2, $prime_z) == 0;
    }

    # Find largest exponent e >= 1 such that b^ord == 1 (mod p^e)
    my sub wieferich_exp_uv ($p, $ord_uv) {
        Rmpz_set_ui($prime_pow, $p);
        my $exp = 1;
        while (1) {
            Rmpz_mul_ui($prime_pow, $prime_pow, $p);
            Rmpz_powm_ui($rem_mpz, $base, $ord_uv, $prime_pow);
            return $exp if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            ++$exp;
        }
    }

    my sub wieferich_exp_mpz ($prime_z, $ord_z) {
        Rmpz_set($prime_pow, $prime_z);
        my $exp = 1;
        while (1) {
            Rmpz_mul($prime_pow, $prime_pow, $prime_z);
            Rmpz_powm($rem_mpz, $base, $ord_z, $prime_pow);
            return $exp if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            ++$exp;
        }
    }

    my sub check_wieferich_mpz ($prime_z) {
        Rmpz_fdiv_r($rem_mpz, $base, $prime_z);
        return if Rmpz_sgn($rem_mpz) == 0;

        Rmpz_mul($prime_pow, $prime_z, $prime_z);
        Rmpz_sub_ui($tmp, $prime_z, 1);
        Rmpz_powm($rem_mpz, $base, $tmp, $prime_pow);
        if (Rmpz_cmp_ui($rem_mpz, 1) == 0) {
            my $ord_str = Math::Prime::Util::GMP::znorder(Rmpz_get_str($base, 10), Rmpz_get_str($prime_z, 10));
            my $ord_z   = Rmpz_init_set_str("$ord_str", 10);
            my $t       = Rmpz_scan1($ord_z, 0);
            my $exp     = wieferich_exp_mpz($prime_z, $ord_z);
            push @wieferich_primes, [Rmpz_init_set($prime_z), $exp, $ord_z, $t] if $exp > 1;
        }
    }

    # Extend Wieferich prime table on demand up to $limit_z
    my sub extend_wieferich ($limit_z) {
        my $limit_uv = Rmpz_fits_ulong_p($limit_z) ? Rmpz_get_ui($limit_z) : undef;

        if (!defined $wief_checked_mpz) {
            return if defined($limit_uv) && $limit_uv <= $wief_checked_uv;

            while (1) {
                my $np = next_prime($wief_checked_uv);
                if (!ref($np) && $np <= ULONG_MAX) {
                    last if defined($limit_uv) && $np > $limit_uv;
                    $wief_checked_uv = $np;

                    my $is_wief = 0;
                    if ($np <= 65535) {
                        my $p2       = $np * $np;
                        my $b_mod_p2 = Rmpz_fdiv_ui($base, $p2);
                        next if $b_mod_p2 % $np == 0;
                        $is_wief = (powmod($b_mod_p2, $np - 1, $p2) == 1) ? 1 : 0;
                    }
                    else {
                        next if Rmpz_divisible_ui_p($base, $np);
                        Rmpz_ui_pow_ui($prime_pow, $np, 2);
                        Rmpz_powm_ui($rem_mpz, $base, $np - 1, $prime_pow);
                        $is_wief = (Rmpz_cmp_ui($rem_mpz, 1) == 0) ? 1 : 0;
                    }

                    if ($is_wief) {
                        my $b_mod_p = Rmpz_fdiv_ui($base, $np);
                        my $ord_uv  = znorder($b_mod_p, $np);
                        my $t       = valuation($ord_uv, 2);
                        my $ord_z   = Rmpz_init_set_ui($ord_uv);
                        my $exp     = wieferich_exp_uv($np, $ord_uv);
                        push @wieferich_primes, [$np, $exp, $ord_z, $t] if $exp > 1;
                    }
                }
                else {
                    return if defined($limit_uv);
                    Rmpz_set_str($scan_exp, "$np", 10);
                    return if Rmpz_cmp($scan_exp, $limit_z) > 0;
                    $wief_checked_mpz = Rmpz_init_set($scan_exp);
                    check_wieferich_mpz($wief_checked_mpz);
                    last;
                }
            }
            return if !defined $wief_checked_mpz;
        }

        while (1) {
            Rmpz_set_str($scan_exp, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($wief_checked_mpz, 10)), 10);
            last if Rmpz_cmp($scan_exp, $limit_z) > 0;
            Rmpz_set($wief_checked_mpz, $scan_exp);
            check_wieferich_mpz($wief_checked_mpz);
        }
    }

    # ---- Terminal prime resolution (n = mult * q) ---------------------------

    my sub emit_terminal ($mult, $q_mpz) {
        Rmpz_mul($emit_n, $mult, $q_mpz);
        record($emit_n);
    }

    # Scan arithmetic progression q = start + j * step <= hi for the smallest
    # prime q in the active class with b^(mult - 1) == 1 (mod q) and gcd(q, mbase) = 1.
    my sub scan_terminal ($mult, $start, $step, $hi, $mbase, $m_nontrivial) {
        Rmpz_sub($scan_steps, $hi, $start);
        Rmpz_fdiv_q($scan_steps, $scan_steps, $step);
        my $steps = Rmpz_fits_ulong_p($scan_steps) ? Rmpz_get_ui($scan_steps) + 1 : ULONG_MAX;

        Rmpz_sub_ui($scan_exp, $mult, 1);    # D = mult - 1

        # Optimization: when many progression steps remain and b^D - 1 is <= 192 bits,
        # factor G = b^D - 1 directly since every valid terminal prime q must divide G.
        if ($steps >= 16 && Rmpz_sizeinbase($scan_exp, 2) <= 22) {
            my $d_uv = Rmpz_get_ui($scan_exp);
            if ($steps > 8 + $d_uv / 30 && $d_uv * (Rmpz_sizeinbase($base, 2) - 1) <= 192) {
                Rmpz_pow_ui($g_poly, $base, $d_uv);
                Rmpz_sub_ui($g_poly, $g_poly, 1);

                if (Rmpz_sizeinbase($g_poly, 2) <= 192) {
                    return if Rmpz_cmp_ui($g_poly, 1) == 0;

                    my %seen;
                    my @factors = sort { length($a) <=> length($b) || $a cmp $b }
                      grep { !$seen{$_}++ } Math::Prime::Util::GMP::factor(Rmpz_get_str($g_poly, 10));

                    for my $factor_str (@factors) {
                        Rmpz_set_str($scan_q, "$factor_str", 10);
                        next if Rmpz_cmp($scan_q, $start) < 0;
                        last if Rmpz_cmp($scan_q, $hi) > 0;
                        Rmpz_sub($scan_diff, $scan_q, $start);
                        next if !Rmpz_divisible_p($scan_diff, $step);
                        next if $m_nontrivial && Rmpz_divisible_p($mbase, $scan_q);
                        next if !class_ok_mpz($scan_q);
                        emit_terminal($mult, $scan_q);
                        return;
                    }
                    return;
                }
            }
        }

        # Fast native UV progression walk when all parameters fit in unsigned long
        if (   Rmpz_fits_ulong_p($scan_exp)
            && Rmpz_fits_ulong_p($hi)
            && Rmpz_fits_ulong_p($step)) {

            my ($q_uv, $hi_uv, $step_uv, $exp_uv) = (Rmpz_get_ui($start), Rmpz_get_ui($hi), Rmpz_get_ui($step), Rmpz_get_ui($scan_exp),);

            for (; $q_uv <= $hi_uv ; $q_uv += $step_uv) {
                next if !is_prime($q_uv);
                my $b_mod_q = Rmpz_fdiv_ui($base, $q_uv);
                next if $b_mod_q == 0 || powmod($b_mod_q, $exp_uv, $q_uv) != 1;
                next if !class_ok_uv($q_uv);
                next if $m_nontrivial && Rmpz_divisible_ui_p($mbase, $q_uv);
                Rmpz_set_ui($scan_q, $q_uv);
                emit_terminal($mult, $scan_q);
                return;
            }
            return;
        }

        # General Math::GMPz progression walk
        Rmpz_set($scan_q, $start);
        for (; Rmpz_cmp($scan_q, $hi) <= 0 ; Rmpz_add($scan_q, $scan_q, $step)) {
            next if !mpz_is_prime($scan_q);
            Rmpz_powm($rem_mpz, $base, $scan_exp, $scan_q);
            next if Rmpz_cmp_ui($rem_mpz, 1) != 0;
            next if $m_nontrivial && Rmpz_divisible_p($mbase, $scan_q);
            next if !class_ok_mpz($scan_q);
            emit_terminal($mult, $scan_q);
            return;
        }
    }

    # ---- Recursive search for n = mbase * q in class $t ---------------------
    # mbase is a product of $r Wieferich prime powers; q is a squarefree product
    # of $c = $k - $r distinct primes in class $t coprime to mbase.

    my sub search_combo ($t, $floor_bound, $mbase, $l0, $r) {
        my $c = $k - $r;
        return if $c < 0 || Rmpz_cmp($mbase, $live_upper) > 0;

        Rmpz_gcd($tmp, $mbase, $l0);
        return if Rmpz_cmp_ui($tmp, 1) != 0;

        # c == 0: all k distinct prime factors are Wieferich prime powers
        if ($c == 0) {
            record($mbase);
            return;
        }

        my $m_nontrivial = (Rmpz_cmp_ui($mbase, 1) > 0) ? 1 : 0;

        # c == 1: single terminal prime q with q == mbase^(-1) (mod l0)
        if ($c == 1) {
            my $qmax = $tmp;
            my $qmin = $tmp2;
            my $aq   = $tmp3;

            Rmpz_fdiv_q($qmax, $live_upper, $mbase);
            Rmpz_set_ui($qmin, 3);

            if (Rmpz_cmp($floor_bound, $mbase) > 0) {
                Rmpz_cdiv_q($aq, $floor_bound, $mbase);
                Rmpz_set($qmin, $aq) if Rmpz_cmp($aq, $qmin) > 0;
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            inv_mod($prog_start, $mbase, $l0) or return;
            return if Rmpz_cmp($prog_start, $qmax) > 0;

            # Double the step size when modulus l0 is odd, since q must be odd
            if (Rmpz_tstbit($l0, 0)) {
                Rmpz_add($prog_start, $prog_start, $l0) if !Rmpz_tstbit($prog_start, 0);
                Rmpz_mul_2exp($prog_step, $l0, 1);
            }
            else {
                Rmpz_set($prog_step, $l0);
            }

            if (Rmpz_cmp($prog_start, $qmin) < 0) {
                Rmpz_sub($cls_tmp1, $qmin, $prog_start);
                Rmpz_cdiv_q($cls_tmp1, $cls_tmp1, $prog_step);
                Rmpz_addmul($prog_start, $cls_tmp1, $prog_step);
            }
            return if Rmpz_cmp($prog_start, $qmax) > 0;

            scan_terminal($mbase, $prog_start, $prog_step, $qmax, $mbase, $m_nontrivial);
            return;
        }

        # c >= 2: lazily generate primes of class $t and their multiplicative orders
        my (@class_primes, @prime_orders);
        my $cur_p         = 2;
        my $cur_p_z       = undef;
        my $next_z        = Rmpz_init();
        my $exhausted     = 0;
        my $max_p_allowed = undef;

        my sub ensure_prime ($idx, $cap_uv = undef, $cap_z = undef) {
            return 1 if $idx <= $#class_primes;
            return 0 if $exhausted;

            while ($#class_primes < $idx) {
                if (!defined $cur_p_z) {
                    my $np = next_prime($cur_p);
                    if (!ref($np) && $np <= ULONG_MAX) {
                        return 0 if defined($cap_uv) && $np > $cap_uv;
                        if (defined $cap_z) {
                            Rmpz_set_ui($scan_exp, $np);
                            if (Rmpz_cmp($scan_exp, $cap_z) > 0) {
                                $exhausted = 1 if defined($max_p_allowed) && $cap_z == $max_p_allowed;
                                return 0;
                            }
                        }
                        $cur_p = $np;

                        next if !class_ok_uv($cur_p);
                        next
                          if $m_nontrivial
                          && (Rmpz_divisible_ui_p($mbase, $cur_p) || Rmpz_divisible_ui_p($l0, $cur_p));

                        my $b_mod_p = Rmpz_fdiv_ui($base, $cur_p);
                        my $ord_uv  = znorder($b_mod_p, $cur_p);
                        my $ord_z   = Rmpz_init_set_ui($ord_uv);

                        # Since (n / p) == 1 (mod z_p) and (n / p) > 1, we have n >= p * (z_p + 1)
                        Rmpz_add_ui($scan_exp, $ord_z, 1);
                        Rmpz_mul_ui($scan_exp, $scan_exp, $cur_p);
                        next if Rmpz_cmp($scan_exp, $live_upper) > 0;

                        push @class_primes, $cur_p;
                        push @prime_orders, $ord_z;
                        next;
                    }

                    return 0 if defined($cap_uv);
                    Rmpz_set_str($next_z, "$np", 10);
                    if (defined $cap_z && Rmpz_cmp($next_z, $cap_z) > 0) {
                        $exhausted = 1 if defined($max_p_allowed) && $cap_z == $max_p_allowed;
                        return 0;
                    }
                    $cur_p_z = Rmpz_init_set($next_z);
                }
                else {
                    return 0 if defined($cap_uv);
                    Rmpz_set_str($next_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($cur_p_z, 10)), 10);
                    if (defined $cap_z && Rmpz_cmp($next_z, $cap_z) > 0) {
                        $exhausted = 1 if defined($max_p_allowed) && $cap_z == $max_p_allowed;
                        return 0;
                    }
                    Rmpz_set($cur_p_z, $next_z);
                }

                next if !class_ok_mpz($cur_p_z);
                next if $m_nontrivial && (Rmpz_divisible_p($mbase, $cur_p_z) || Rmpz_divisible_p($l0, $cur_p_z));

                my $ord_str = Math::Prime::Util::GMP::znorder(Rmpz_get_str($base, 10), Rmpz_get_str($cur_p_z, 10));
                my $ord_z   = Rmpz_init_set_str("$ord_str", 10);

                Rmpz_add_ui($scan_exp, $ord_z, 1);
                Rmpz_mul($scan_exp, $scan_exp, $cur_p_z);
                next if Rmpz_cmp($scan_exp, $live_upper) > 0;

                push @class_primes, Rmpz_init_set($cur_p_z);
                push @prime_orders, $ord_z;
            }

            return 1;
        }

        # prefix[j] = mbase * (product of the j smallest allowed primes in class $t)
        my @prefix = (Rmpz_init_set($mbase));
        for my $j (1 .. $c) {
            Rmpz_fdiv_q($tmp, $live_upper, $prefix[$j - 1]);
            my $ok =
                Rmpz_fits_ulong_p($tmp)
              ? ensure_prime($j - 1, Rmpz_get_ui($tmp), undef)
              : ensure_prime($j - 1, undef,             $tmp);
            return if !$ok;

            my $prod = Rmpz_init();
            my $pj   = $class_primes[$j - 1];
            if (!ref($pj)) {
                Rmpz_mul_ui($prod, $prefix[$j - 1], $pj);
            }
            else {
                Rmpz_mul($prod, $prefix[$j - 1], $pj);
            }
            return if Rmpz_cmp($prod, $live_upper) > 0;
            push @prefix, $prod;
        }

        my $eff_floor     = Rmpz_init_set($floor_bound);
        my $floor_matters = (Rmpz_cmp($eff_floor, $prefix[$c]) > 0) ? 1 : 0;
        Rmpz_set($eff_floor, $prefix[$c]) if !$floor_matters;

        # Upper bound on any non-terminal prime
        $max_p_allowed = Rmpz_init_set_ui(3);
        for my $depth (0 .. $c - 2) {
            Rmpz_fdiv_q($tmp, $live_upper, $prefix[$depth]);
            Rmpz_root($tmp, $tmp, $c - $depth);
            Rmpz_set($max_p_allowed, $tmp) if Rmpz_cmp($tmp, $max_p_allowed) > 0;
        }
        my $max_p_uv = Rmpz_fits_ulong_p($max_p_allowed) ? Rmpz_get_ui($max_p_allowed) : undef;

        # Per-depth recursion arrays
        my @depth_m    = map { Rmpz_init() } 0 .. $c;
        my @depth_lcm  = map { Rmpz_init() } 0 .. $c;
        my @depth_qmax = map { Rmpz_init() } 0 .. $c;
        my @depth_qmin = map { Rmpz_init() } 0 .. $c;
        my @depth_aq   = map { Rmpz_init() } 0 .. $c;
        Rmpz_set($depth_m[0],   $mbase);
        Rmpz_set($depth_lcm[0], $l0);

        my $search = sub ($depth, $start_idx, $rem) {
            my $m    = $depth_m[$depth];
            my $lcm  = $depth_lcm[$depth];
            my $qmax = $depth_qmax[$depth];
            my $qmin = $depth_qmin[$depth];
            my $aq   = $depth_aq[$depth];

            Rmpz_fdiv_q($qmax, $live_upper, $m);

            # Any valid next prime p satisfies p^rem <= qmax
            Rmpz_root($tmp, $qmax, $rem);
            my $hi_z  = Rmpz_init_set($tmp);
            my $hi_uv = Rmpz_fits_ulong_p($hi_z) ? Rmpz_get_ui($hi_z) : undef;

            return if !ensure_prime($start_idx, $hi_uv, $hi_z);
            my $lo = $class_primes[$start_idx];
            return if (!ref($lo) ? (defined($hi_uv) && $lo > $hi_uv) : (Rmpz_cmp($lo, $hi_z) > 0));

            # Lower bound on cofactor: product of the next $rem primes of the class
            if (!ref($lo)) {
                Rmpz_set_ui($qmin, $lo);
            }
            else {
                Rmpz_set($qmin, $lo);
            }
            for my $offset (1 .. $rem - 1) {
                my $idx = $start_idx + $offset;
                if (ensure_prime($idx, $max_p_uv, $max_p_allowed)) {
                    my $pk = $class_primes[$idx];
                    if (!ref($pk)) {
                        Rmpz_mul_ui($qmin, $qmin, $pk);
                    }
                    else {
                        Rmpz_mul($qmin, $qmin, $pk);
                    }
                }
                else {
                    Rmpz_add_ui($tmp, $max_p_allowed, 1);
                    Rmpz_mul($qmin, $qmin, $tmp);
                }
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }

            if ($floor_matters) {
                Rmpz_cdiv_q($aq, $eff_floor, $m);
                if (Rmpz_cmp($aq, $qmin) > 0) {
                    Rmpz_set($qmin, $aq);
                    return if Rmpz_cmp($qmin, $qmax) > 0;
                }
            }

            # ---- Forced completion via arithmetic progression ---------------
            # Every completion satisfies m*q == 1 (mod lcm), i.e., q = cand_start + j*lcm.
            if (Rmpz_cmp_ui($lcm, 1) > 0) {
                Rmpz_invert($cand_start, $m, $lcm) or die "Internal error: modular inverse does not exist\n";

                if (Rmpz_cmp($cand_start, $qmin) < 0) {
                    Rmpz_sub($tmp, $qmin, $cand_start);
                    Rmpz_cdiv_q($tmp, $tmp, $lcm);
                    Rmpz_addmul($cand_start, $tmp, $lcm);
                }
                return if Rmpz_cmp($cand_start, $qmax) > 0;

                Rmpz_sub($tmp, $qmax, $cand_start);
                Rmpz_fdiv_q($tmp, $tmp, $lcm);

                if (Rmpz_fits_slong_p($tmp) && Rmpz_sizeinbase($qmax, 2) <= FORCE_BITS) {
                    my $cand_count = Rmpz_get_ui($tmp) + 1;

                    # Estimate number of primes the recursive loop would otherwise inspect
                    my $threshold = FORCE_COUNT;
                    if (FORCE_RATIO > 0) {
                        my $lo_val = !ref($lo)       ? $lo    : Rmpz_get_d($lo);
                        my $hi_val = defined($hi_uv) ? $hi_uv : Rmpz_get_d($hi_z);
                        my $est_primes =
                          $hi_val > $lo_val
                          ? ($hi_val / log($hi_val) - $lo_val / log($lo_val > 2 ? $lo_val : 3))
                          : 1;
                        $est_primes = 1 if $est_primes < 1;
                        my $by_cost = FORCE_RATIO * $est_primes;
                        $threshold = $by_cost if $by_cost > $threshold;
                    }

                    if ($cand_count <= $threshold) {
                        Rmpz_set($cand_q, $cand_start);
                        my $lo_str = !ref($lo) ? $lo : Rmpz_get_str($lo, 10);

                        while (Rmpz_cmp($cand_q, $qmax) <= 0) {
                            my $q_val = Rmpz_fits_ulong_p($cand_q) ? Rmpz_get_ui($cand_q) : Rmpz_get_str($cand_q, 10);

                            if (is_rough($q_val, $lo_str)) {
                                my $pass = 1;
                                if ($rem > 1) {

                                    # Fast Fermat test before factoring cand_q
                                    Rmpz_mul($cand_n, $m, $cand_q);
                                    Rmpz_sub_ui($cand_n_minus_1, $cand_n, 1);
                                    Rmpz_powm($rem_mpz, $base, $cand_n_minus_1, $cand_n);
                                    $pass = 0 if Rmpz_cmp_ui($rem_mpz, 1) != 0;
                                    $pass = 0 if $pass && !is_almost_prime($rem, $q_val);
                                }
                                else {
                                    $pass = 0 if !is_prime($q_val);
                                }

                                if ($pass) {
                                    my @factors = ($rem == 1) ? ([$q_val, 1]) : factor_exp($q_val);
                                    if (@factors == $rem) {
                                        my $ok = 1;
                                        Rmpz_mul($cand_n, $m, $cand_q);
                                        Rmpz_sub_ui($cand_n_minus_1, $cand_n, 1);
                                        for my $prime_exp (@factors) {
                                            my ($p_str, $exp) = @$prime_exp;
                                            if ($exp != 1) { $ok = 0; last }
                                            Rmpz_set_str($tmp3, "$p_str", 10);
                                            if (!ref($lo) ? (Rmpz_cmp_ui($tmp3, $lo) < 0) : (Rmpz_cmp($tmp3, $lo) < 0)) {
                                                $ok = 0;
                                                last;
                                            }
                                            if ($m_nontrivial && Rmpz_divisible_p($mbase, $tmp3)) { $ok = 0; last }
                                            if (!class_ok_mpz($tmp3))                             { $ok = 0; last }
                                            Rmpz_powm($rem_mpz, $base, $cand_n_minus_1, $tmp3);
                                            if (Rmpz_cmp_ui($rem_mpz, 1) != 0) { $ok = 0; last }
                                        }
                                        if ($ok) {
                                            record($cand_n);
                                            return;    # Increasing order guarantees the first hit is minimal
                                        }
                                    }
                                }
                            }
                            Rmpz_add($cand_q, $cand_q, $lcm);
                        }
                        return;
                    }
                }
            }

            # ---- Recursive branching (rem > 2) ------------------------------
            if ($rem > 2) {
                my $child_m   = $depth_m[$depth + 1];
                my $child_lcm = $depth_lcm[$depth + 1];

                for (my $i = $start_idx ; ; ++$i) {
                    last if !ensure_prime($i, $hi_uv, $hi_z);
                    my $p = $class_primes[$i];
                    last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_z) > 0));
                    my $ord_z = $prime_orders[$i];

                    # No prime dividing m may divide z_p (otherwise it divides both n and n - 1)
                    Rmpz_gcd($tmp, $m, $ord_z);
                    next if Rmpz_cmp_ui($tmp, 1) != 0;

                    Rmpz_lcm($child_lcm, $lcm, $ord_z);
                    next if Rmpz_cmp($child_lcm, $live_upper) >= 0;

                    if (!ref($p)) {
                        Rmpz_mul_ui($child_m, $m, $p);
                    }
                    else {
                        Rmpz_mul($child_m, $m, $p);
                    }
                    __SUB__->($depth + 1, $i + 1, $rem - 1);

                    if (defined $best) {
                        Rmpz_fdiv_q($qmax, $live_upper, $m);
                        Rmpz_root($hi_z, $qmax, $rem);
                        $hi_uv = Rmpz_fits_ulong_p($hi_z) ? Rmpz_get_ui($hi_z) : undef;
                        last
                          if (
                              !ref($p)
                              ? (defined($hi_uv) && $p >= $hi_uv)
                              : (Rmpz_cmp($p, $hi_z) >= 0)
                             );
                    }
                }
                return;
            }

            # ---- Tail step (rem == 2: choose penultimate p and terminal q) --
            for (my $i = $start_idx ; ; ++$i) {
                last if !ensure_prime($i, $hi_uv, $hi_z);
                my $p = $class_primes[$i];
                last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_z) > 0));

                Rmpz_lcm($tail_lcm, $lcm, $prime_orders[$i]);
                if (!ref($p)) {
                    Rmpz_mul_ui($tail_m, $m, $p);
                }
                else {
                    Rmpz_mul($tail_m, $m, $p);
                }

                # Modular inverse exists iff gcd(tail_m, tail_lcm) == 1
                inv_mod($prog_start, $tail_m, $tail_lcm) or next;

                if (!ref($p)) {
                    Rmpz_fdiv_q_ui($tail_hi, $qmax, $p);
                }
                else {
                    Rmpz_fdiv_q($tail_hi, $qmax, $p);
                }
                next if Rmpz_cmp($prog_start, $tail_hi) > 0;

                # Double the step size when modulus tail_lcm is odd
                if (Rmpz_tstbit($tail_lcm, 0)) {
                    Rmpz_add($prog_start, $prog_start, $tail_lcm) if !Rmpz_tstbit($prog_start, 0);
                    Rmpz_mul_2exp($prog_step, $tail_lcm, 1);
                }
                else {
                    Rmpz_set($prog_step, $tail_lcm);
                }

                if (!ref($p)) {
                    Rmpz_set_ui($tail_lo, $p);
                    Rmpz_add_ui($tail_lo, $tail_lo, 2);
                }
                else {
                    Rmpz_add_ui($tail_lo, $p, 2);
                }

                if ($floor_matters) {
                    if (!ref($p)) {
                        Rmpz_cdiv_q_ui($tmp2, $aq, $p);
                    }
                    else {
                        Rmpz_cdiv_q($tmp2, $aq, $p);
                    }
                    Rmpz_set($tail_lo, $tmp2) if Rmpz_cmp($tmp2, $tail_lo) > 0;
                }

                if (Rmpz_cmp($prog_start, $tail_lo) < 0) {
                    Rmpz_sub($tmp2, $tail_lo, $prog_start);
                    Rmpz_cdiv_q($tmp2, $tmp2, $prog_step);
                    Rmpz_addmul($prog_start, $tmp2, $prog_step);
                }
                next if Rmpz_cmp($prog_start, $tail_hi) > 0;

                scan_terminal($tail_m, $prog_start, $prog_step, $tail_hi, $mbase, $m_nontrivial);

                if (defined $best) {
                    Rmpz_fdiv_q($qmax, $live_upper, $m);
                    Rmpz_root($hi_z, $qmax, 2);
                    $hi_uv = Rmpz_fits_ulong_p($hi_z) ? Rmpz_get_ui($hi_z) : undef;
                    last
                      if (
                          !ref($p)
                          ? (defined($hi_uv) && $p >= $hi_uv)
                          : (Rmpz_cmp($p, $hi_z) >= 0)
                         );
                }
            }
        };

        $search->(0, 0, $c);
    }

    # ---- Search one 2-adic class (squarefree + Wieferich prime power cases) --

    my $one = Rmpz_init_set_ui(1);

    my sub search_class ($t, $floor_bound) {

        # Squarefree solutions (no Wieferich prime powers)
        search_combo($t, $floor_bound, $one, $one, 0);

        # Solutions divisible by one or more Wieferich prime powers w^e (e >= 2)
        my @combos = ([$one, $one, 0]);

        for my $wief (@wieferich_primes) {
            my ($p, $max_exp, $ord_z, $wief_t) = @$wief;
            next if $wief_t != $t;
            my @extended;
            for my $combo (@combos) {
                my ($m0, $l0, $r) = @$combo;
                next if $r + 1 > $k;
                for my $exp (2 .. $max_exp) {
                    my $next_m = Rmpz_init();
                    if (!ref($p)) {
                        Rmpz_ui_pow_ui($next_m, $p, $exp);
                    }
                    else {
                        Rmpz_pow_ui($next_m, $p, $exp);
                    }
                    Rmpz_mul($next_m, $next_m, $m0);
                    last if Rmpz_cmp($next_m, $live_upper) > 0;
                    my $next_lcm = Rmpz_init();
                    Rmpz_lcm($next_lcm, $ord_z, $l0);
                    push @extended, [$next_m, $next_lcm, $r + 1];
                }
            }
            push @combos, @extended;
        }

        shift @combos;    # Skip the squarefree base case already searched above

        for my $combo (@combos) {
            search_combo($t, $floor_bound, @$combo);
        }
    }

    # ---- Main driver --------------------------------------------------------

    if ($k == 1) {

        # For k = 1, the smallest solution is p^2 for the smallest Wieferich prime p to base b
        my $p   = 2;
        my $p_z = undef;

        while (1) {
            if (!defined $p_z) {
                my $np = next_prime($p);
                if (!ref($np) && $np <= ULONG_MAX) {
                    $p = $np;
                    if ($p <= 65535) {
                        my $p2       = $p * $p;
                        my $b_mod_p2 = Rmpz_fdiv_ui($base, $p2);
                        next if $b_mod_p2 % $p == 0;
                        if (powmod($b_mod_p2, $p - 1, $p2) == 1) {
                            $best = Rmpz_init_set_ui($p2);
                            last;
                        }
                    }
                    else {
                        next if Rmpz_divisible_ui_p($base, $p);
                        Rmpz_ui_pow_ui($prime_pow, $p, 2);
                        Rmpz_powm_ui($rem_mpz, $base, $p - 1, $prime_pow);
                        if (Rmpz_cmp_ui($rem_mpz, 1) == 0) {
                            $best = Rmpz_init_set($prime_pow);
                            last;
                        }
                    }
                    next;
                }
                $p_z = Rmpz_init_set_str("$np", 10);
            }
            else {
                Rmpz_set_str($p_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_z, 10)), 10);
            }

            Rmpz_fdiv_r($rem_mpz, $base, $p_z);
            next if Rmpz_sgn($rem_mpz) == 0;

            Rmpz_mul($prime_pow, $p_z, $p_z);
            Rmpz_sub_ui($tmp, $p_z, 1);
            Rmpz_powm($rem_mpz, $base, $tmp, $prime_pow);
            if (Rmpz_cmp_ui($rem_mpz, 1) == 0) {
                $best = Rmpz_init_set($prime_pow);
                last;
            }
        }
    }
    else {
        # prefix0[j] = product of the j smallest odd primes not dividing base
        my @prefix0 = (Rmpz_init_set_ui(1));
        {
            my $p   = 2;
            my $p_z = undef;
            for my $j (1 .. $k) {
                my $prod = Rmpz_init();
                while (1) {
                    if (!defined $p_z) {
                        my $np = next_prime($p);
                        if (!ref($np) && $np <= ULONG_MAX) {
                            $p = $np;
                            next if Rmpz_divisible_ui_p($base, $p);
                            Rmpz_mul_ui($prod, $prefix0[$j - 1], $p);
                            last;
                        }
                        $p_z = Rmpz_init_set_str("$np", 10);
                    }
                    else {
                        Rmpz_set_str($p_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_z, 10)), 10);
                    }

                    next if Rmpz_divisible_p($base, $p_z);
                    Rmpz_mul($prod, $prefix0[$j - 1], $p_z);
                    last;
                }
                push @prefix0, $prod;
            }
        }

        Rmpz_set($window_low, $prefix0[$k]) if Rmpz_cmp($window_low, $prefix0[$k]) < 0;

        # Expand the search window geometrically by 8x until the minimal solution is found
        my $window_high = Rmpz_init_set($window_low);
        Rmpz_mul_ui($window_high, $window_high, 64);
        Rmpz_set_ui($window_high, 10_000) if Rmpz_cmp_ui($window_high, 10_000) < 0;

        my $wief_limit = Rmpz_init();

        while (!defined $best) {
            Rmpz_set($live_upper, $window_high);

            # Any Wieferich prime w with w^2 | n satisfies w <= sqrt(live_upper / prefix0[k - 1])
            Rmpz_fdiv_q($wief_limit, $live_upper, $prefix0[$k - 1]);
            Rmpz_sqrt($wief_limit, $wief_limit);
            extend_wieferich($wief_limit);

            my $max_bits = Rmpz_sizeinbase($live_upper, 2);
            for (my $t = 0 ; $t * $k < $max_bits ; ++$t) {
                $class_exp = $t == 0 ? 0 : $t - 1;
                $class_res = $t == 0 ? 1 : -1;

                search_class($t, $window_low);
            }

            last if defined $best;

            Rmpz_add_ui($window_low, $window_high, 1);
            Rmpz_mul_ui($window_high, $window_high, 8);
        }
    }

    return $best;
}

for my $n (2 .. 40) {
    say "$n ", smallest_strong_fermat_psp_to_base($n, $n);
}
