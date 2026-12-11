#!/usr/bin/env perl

# Generate all strong pseudoprimes simultaneously to multiple bases b_1, ..., b_m >= 2
# with exactly k >= 1 distinct prime factors in a given range [A, B].
#
# Requires Math::Prime::Util >= 0.74, Math::Prime::Util::GMP, and Math::GMPz.
#
# How the algorithm works
# -----------------------
# 1. Mathematical characterization:
#    Let n = p_1^(e_1) * ... * p_k^(e_k) be odd and composite, and for each prime p | n
#    and base b_i (with p \nmid b_i), let ord_p(b_i) be the multiplicative order of b_i
#    modulo p, z_p = lcm_i(ord_p(b_i)), and t_i(p) = v_2(ord_p(b_i)) be the 2-adic
#    valuation of ord_p(b_i). Then n is a strong pseudoprime to all bases b_1, ..., b_m iff:
#      (a) z_p | (n - 1) for every prime p | n,
#      (b) the 2-adic class vector (t_1(p), ..., t_m(p)) is identical for every p | n, and
#      (c) any repeated prime factor (e_j >= 2) is a simultaneous Wieferich prime to all
#          bases, satisfying b_i^(ord_p(b_i)) == 1 (mod p^(e_j)) for every base b_i.
#
# 2. Base reduction and on-demand Wieferich / class discovery:
#    - Bases that are integer powers of another base are removed (since a strong
#      pseudoprime to c is automatically a strong pseudoprime to c^j for all j >= 1).
#    - For k = 1, solutions are strictly Wieferich prime powers p^e (e >= 2, p <= sqrt(B)).
#    - For k >= 2, a single lazy pass with next_prime up to max(wief_limit, B^(1/k))
#      collects all simultaneous Wieferich primes (with their maximum valid exponents and
#      combined orders) and all distinct class tuples (t_1, ..., t_m) occurring below B^(1/k).
#
# 3. Class-by-class recursive search:
#    - Because all prime factors of a solution share the same 2-adic class (t_1, ..., t_m),
#      each class is searched independently. Testing membership in a class requires only one
#      modular exponentiation per base: b_i^((p-1) / 2^(v_2(p-1) - ce_i)) == cr_i (mod p),
#      where (ce_i, cr_i) = (0, 1) if t_i = 0, and (t_i - 1, -1) if t_i >= 1.
#    - Within a class, we first search squarefree products (mbase = 1), then products
#      mbase = prod w_j^(e_j) of simultaneous Wieferich prime powers in that class.
#    - Primes of the active class are generated lazily via next_prime without preallocating
#      prime tables, immediately discarding primes where p * (z_p + 1) > B.
#    - At depth d with partial product m and L = lcm_{p | m}(z_p), any valid cofactor q
#      satisfies m * q == 1 (mod L). When the arithmetic progression q = F + t*L has very
#      few candidates ("forced completion"), candidates are factored directly.
#    - When two primes remain (p and terminal prime q), q is constrained to the progression
#      q == (m*p)^(-1) (mod lcm(L, z_p)) (with step doubled when the modulus is odd) and
#      also divides G = gcd_i(b_i^(m*p - 1) - 1); when the progression is long and G is
#      compact, factoring G finds all terminal primes immediately.
#
# 4. 32-bit Windows compatibility:
#    - All conversions between Math::GMPz and Perl scalars check Rmpz_fits_ulong_p /
#      Rmpz_fits_slong_p and UV_MAX_32 (4294967295) so native 32-bit GMP *_ui functions
#      never overflow on 32-bit Windows builds.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use List::Util             qw(max);
use Math::GMPz             qw(:mpz);
use Math::Prime::Util      qw(:all);
use Math::Prime::Util::GMP ();

use constant {
              UV_MAX_32   => do { Math::GMPz::Rmpz_fits_ulong_p(Math::GMPz::Rmpz_init_set_str(~0, 10)) ? ~0 : 0xffffffff },
              FORCE_BITS  => 64,      # Max bit size of q_max to allow direct cofactor factoring
              FORCE_COUNT => 16,      # Always factor directly when at most this many candidates remain
              FORCE_RATIO => 0.75,    # Also factor directly when candidates <= ratio * estimated primes
             };

sub _to_mpz ($val) {
    return Rmpz_init_set($val) if ref($val) eq 'Math::GMPz';
    return Rmpz_init_set_str("$val", 10);
}

# Return an arrayref of Math::GMPz containing all strong pseudoprimes simultaneously
# to all bases in $bases_in with exactly $k distinct prime factors in [$A_in, $B_in].
sub strong_fermat_psp_range ($bases_in, $k, $A_in, $B_in) {
    my @raw_bases = ref($bases_in) eq 'ARRAY' ? @$bases_in : split(/\s*,\s*/, $bases_in // '');
    die "At least one base >= 2 must be provided\n" if !@raw_bases;

    my (@bases, %seen_base);
    for my $raw (@raw_bases) {
        my $base_z = _to_mpz($raw);
        die "Each base must be an integer >= 2\n" if Rmpz_cmp_ui($base_z, 2) < 0;
        my $str = Rmpz_get_str($base_z, 10);
        next if $seen_base{$str}++;
        push @bases, $base_z;
    }

    # Drop bases that are exact powers c^j (j >= 2) of a smaller base c.
    {
        my @sorted = sort { Rmpz_cmp($a, $b) } @bases;
        my @unique_bases;
        for my $cand (@sorted) {
            my $is_power = 0;
            for my $root (@unique_bases) {
                my $pow = Rmpz_init_set($root);
                Rmpz_mul($pow, $pow, $root) while Rmpz_cmp($pow, $cand) < 0;
                if (Rmpz_cmp($pow, $cand) == 0) {
                    $is_power = 1;
                    last;
                }
            }
            push @unique_bases, $cand if !$is_power;
        }
        @bases = @unique_bases;
    }

    $k = int($k);
    my $lower_orig = _to_mpz($A_in);
    my $upper      = _to_mpz($B_in);

    # Strong pseudoprimes are odd composites >= 9.
    Rmpz_set_ui($lower_orig, 9) if Rmpz_cmp_ui($lower_orig, 9) < 0;
    return []                   if Rmpz_cmp($lower_orig, $upper) > 0;

    my $num_bases = scalar(@bases);
    my @found;

    # Discovered 2-adic classes: key "t_1,...,t_m" -> [t_1, ..., t_m] and max(t_i).
    # @wieferich_primes stores [$prime_uv_or_mpz, $max_exp, $combined_order_mpz, $class_key].
    my (%class_tuples, %class_max_t, @wieferich_primes);

    # Active class test parameters: v_2(ord_p(b_i)) == t_i is checked via
    # b_i^((p - 1) >> (v_2(p - 1) - $class_exp_shift[$i])) == $class_target_rem[$i] (mod p).
    my (@class_exp_shift, @class_target_rem);
    my $max_exp_shift = 0;

    # Reusable Math::GMPz scratch registers
    my ($tmp, $tmp2, $tmp3, $first_cand, $cand_q, $n_minus_1, $cand_n, $rem_mod, $order_odd, $base_pow) =
      map { Rmpz_init() } 1 .. 10;
    my ($next_lcm, $next_mult, $q_hi, $q_lo, $start_q, $term_n, $step, $prime_pow) =
      map { Rmpz_init() } 1 .. 8;
    my ($exp_d, $diff, $factor_z, $divisor, $gcd_val) =
      map { Rmpz_init() } 1 .. 5;

    # ---- helpers --------------------------------------------------------------

    my sub record ($n) {
        return if Rmpz_cmp($n, $lower_orig) < 0 || Rmpz_cmp($n, $upper) > 0;
        push @found, Rmpz_init_set($n);
    }

    my sub inv_mod ($rop, $val, $mod) {
        if (Rmpz_cmp_ui($mod, 1) == 0) {
            Rmpz_set_ui($rop, 1);
            return 1;
        }
        return Rmpz_invert($rop, $val, $mod);
    }

    my sub is_prime_z ($z) {
        return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
    }

    my sub divides_any_base_uv ($p) {
        for my $base (@bases) {
            return 1 if Rmpz_divisible_ui_p($base, $p);
        }
        return 0;
    }

    my sub divides_any_base_z ($p_z) {
        for my $base (@bases) {
            return 1 if Rmpz_divisible_p($base, $p_z);
        }
        return 0;
    }

    # Compute (v_2(ord_p(b_1)), ..., v_2(ord_p(b_m))) for native odd prime p <= UV_MAX_32.
    my sub class_tuple_uv ($p) {
        my $v2       = valuation($p - 1, 2);
        my $odd_part = ($p - 1) >> $v2;
        my @t_list;
        for my $base (@bases) {
            my $b_mod = Rmpz_fdiv_ui($base, $p);
            return undef if $b_mod == 0;
            my $x = powmod($b_mod, $odd_part, $p);
            my $t = 0;
            while ($x != 1) {
                $x = powmod($x, 2, $p);
                ++$t;
            }
            push @t_list, $t;
        }
        return \@t_list;
    }

    # Compute (v_2(ord_p(b_1)), ..., v_2(ord_p(b_m))) for Math::GMPz odd prime p_z.
    my sub class_tuple_z ($p_z) {
        Rmpz_sub_ui($order_odd, $p_z, 1);
        my $v2 = Rmpz_scan1($order_odd, 0);
        Rmpz_fdiv_q_2exp($order_odd, $order_odd, $v2);
        my @t_list;
        for my $base (@bases) {
            Rmpz_fdiv_r($base_pow, $base, $p_z);
            return undef if Rmpz_sgn($base_pow) == 0;
            Rmpz_powm($base_pow, $base, $order_odd, $p_z);
            my $t = 0;
            while (Rmpz_cmp_ui($base_pow, 1) != 0) {
                Rmpz_powm_ui($base_pow, $base_pow, 2, $p_z);
                ++$t;
            }
            push @t_list, $t;
        }
        return \@t_list;
    }

    # Fast check whether native odd prime p <= UV_MAX_32 belongs to the active class.
    my sub in_active_class_uv ($p) {
        my $v2 = valuation($p - 1, 2);
        return 0 if $v2 <= $max_exp_shift;
        for my $i (0 .. $#bases) {
            my $b_mod = Rmpz_fdiv_ui($bases[$i], $p);
            return 0 if $b_mod == 0;
            my $x = powmod($b_mod, ($p - 1) >> ($v2 - $class_exp_shift[$i]), $p);
            if ($class_target_rem[$i] == 1) {
                return 0 if $x != 1;
            }
            else {
                return 0 if $x != $p - 1;
            }
        }
        return 1;
    }

    # Fast check whether Math::GMPz odd prime p_z belongs to the active class.
    my sub in_active_class_z ($p_z) {
        Rmpz_sub_ui($order_odd, $p_z, 1);
        my $v2 = Rmpz_scan1($order_odd, 0);
        return 0 if $v2 <= $max_exp_shift;
        for my $i (0 .. $#bases) {
            Rmpz_fdiv_r($base_pow, $bases[$i], $p_z);
            return 0 if Rmpz_sgn($base_pow) == 0;
            Rmpz_sub_ui($order_odd, $p_z, 1);
            Rmpz_fdiv_q_2exp($order_odd, $order_odd, $v2 - $class_exp_shift[$i]);
            Rmpz_powm($base_pow, $bases[$i], $order_odd, $p_z);
            if ($class_target_rem[$i] == 1) {
                return 0 if Rmpz_cmp_ui($base_pow, 1) != 0;
            }
            else {
                Rmpz_add_ui($base_pow, $base_pow, 1);
                return 0 if Rmpz_cmp($base_pow, $p_z) != 0;
            }
        }
        return 1;
    }

    # Largest exponent e >= 1 with b_i^(ord_p(b_i)) == 1 (mod p^e) for all bases b_i.
    my sub wieferich_max_exp_uv ($p, $orders_uv) {
        Rmpz_set_ui($prime_pow, $p);
        my $exp = 1;
        while (1) {
            Rmpz_mul_ui($prime_pow, $prime_pow, $p);
            for my $i (0 .. $#$orders_uv) {
                Rmpz_powm_ui($rem_mod, $bases[$i], $orders_uv->[$i], $prime_pow);
                return $exp if Rmpz_cmp_ui($rem_mod, 1) != 0;
            }
            ++$exp;
        }
    }

    my sub wieferich_max_exp_z ($p_z, $orders_z) {
        Rmpz_set($prime_pow, $p_z);
        my $exp = 1;
        while (1) {
            Rmpz_mul($prime_pow, $prime_pow, $p_z);
            for my $i (0 .. $#$orders_z) {
                Rmpz_powm($rem_mod, $bases[$i], $orders_z->[$i], $prime_pow);
                return $exp if Rmpz_cmp_ui($rem_mod, 1) != 0;
            }
            ++$exp;
        }
    }

    my sub register_class ($t_list) {
        my $key = join(',', @$t_list);
        if (!exists $class_tuples{$key}) {
            $class_tuples{$key} = $t_list;
            $class_max_t{$key}  = max(@$t_list);
        }
        return $key;
    }

    # Single lazy pass over odd primes using next_prime to:
    #   1) detect simultaneous Wieferich primes p <= $wief_limit_z (into @wieferich_primes), and
    #   2) if $class_limit_z is defined, register all active classes for primes <= $class_limit_z.
    my sub scan_wieferich_and_classes ($wief_limit_z, $class_limit_z = undef) {
        my $scan_limit_z = Rmpz_init_set($wief_limit_z);
        if (defined($class_limit_z) && Rmpz_cmp($class_limit_z, $scan_limit_z) > 0) {
            Rmpz_set($scan_limit_z, $class_limit_z);
        }

        my $scan_uv = Rmpz_fits_ulong_p($scan_limit_z) ? Rmpz_get_ui($scan_limit_z) : undef;
        my $wief_uv = Rmpz_fits_ulong_p($wief_limit_z) ? Rmpz_get_ui($wief_limit_z) : undef;
        my $class_uv =
          defined($class_limit_z)
          ? (Rmpz_fits_ulong_p($class_limit_z) ? Rmpz_get_ui($class_limit_z) : undef)
          : 0;

        my $p   = 2;
        my $p_z = undef;

        while (1) {
            if (!defined $p_z) {
                my $np = next_prime($p);
                if (!ref($np) && $np <= UV_MAX_32) {
                    last if defined($scan_uv) && $np > $scan_uv;
                    $p = $np;

                    my $in_wief  = (!defined($wief_uv) || $p <= $wief_uv)                                ? 1 : 0;
                    my $in_class = (defined($class_limit_z) && (!defined($class_uv) || $p <= $class_uv)) ? 1 : 0;

                    my $class_key;
                    if ($in_class) {
                        my $t_list = class_tuple_uv($p);
                        next if !defined $t_list;
                        $class_key = register_class($t_list);
                    }

                    if ($in_wief) {
                        my $all_wief = 1;
                        if ($p <= 65535) {

                            # $p^2 fits in 32-bit UV; base must be reduced mod $p^2 (not mod $p).
                            my $p2 = $p * $p;
                            for my $base (@bases) {
                                my $b_mod_p2 = Rmpz_fdiv_ui($base, $p2);
                                if (powmod($b_mod_p2, $p - 1, $p2) != 1) {
                                    $all_wief = 0;
                                    last;
                                }
                            }
                        }
                        else {
                            Rmpz_ui_pow_ui($prime_pow, $p, 2);
                            for my $base (@bases) {
                                Rmpz_powm_ui($rem_mod, $base, $p - 1, $prime_pow);
                                if (Rmpz_cmp_ui($rem_mod, 1) != 0) {
                                    $all_wief = 0;
                                    last;
                                }
                            }
                        }

                        if ($all_wief) {
                            my (@orders_uv, @t_list);
                            my $combined_order = Rmpz_init_set_ui(1);
                            for my $base (@bases) {
                                my $b_mod = Rmpz_fdiv_ui($base, $p);
                                my $ord   = znorder($b_mod, $p);
                                push @orders_uv, $ord;
                                push @t_list,    valuation($ord, 2) if !defined $class_key;
                                Rmpz_lcm_ui($combined_order, $combined_order, $ord);
                            }
                            my $max_exp = wieferich_max_exp_uv($p, \@orders_uv);
                            if ($max_exp > 1) {
                                $class_key //= register_class(\@t_list);
                                push @wieferich_primes, [$p, $max_exp, $combined_order, $class_key];
                            }
                        }
                    }
                    next;
                }

                last if defined($scan_uv);
                $p_z = Rmpz_init_set_str("$np", 10);
            }
            else {
                Rmpz_set_str($p_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_z, 10)), 10);
            }

            last if Rmpz_cmp($p_z, $scan_limit_z) > 0;
            my $in_wief  = (Rmpz_cmp($p_z, $wief_limit_z) <= 0) ? 1 : 0;
            my $in_class = (defined($class_limit_z) && Rmpz_cmp($p_z, $class_limit_z) <= 0) ? 1 : 0;

            my $class_key;
            if ($in_class) {
                my $t_list = class_tuple_z($p_z);
                next if !defined $t_list;
                $class_key = register_class($t_list);
            }

            if ($in_wief) {
                Rmpz_mul($prime_pow, $p_z, $p_z);
                Rmpz_sub_ui($tmp, $p_z, 1);
                my $all_wief = 1;
                for my $base (@bases) {
                    Rmpz_powm($rem_mod, $base, $tmp, $prime_pow);
                    if (Rmpz_cmp_ui($rem_mod, 1) != 0) {
                        $all_wief = 0;
                        last;
                    }
                }

                if ($all_wief) {
                    my (@orders_z, @t_list);
                    my $combined_order = Rmpz_init_set_ui(1);
                    my $p_str          = Rmpz_get_str($p_z, 10);
                    for my $base (@bases) {
                        my $ord_str = Math::Prime::Util::GMP::znorder(Rmpz_get_str($base, 10), $p_str);
                        my $ord_z   = Rmpz_init_set_str("$ord_str", 10);
                        push @orders_z, $ord_z;
                        push @t_list,   Rmpz_scan1($ord_z, 0) if !defined $class_key;
                        Rmpz_lcm($combined_order, $combined_order, $ord_z);
                    }
                    my $max_exp = wieferich_max_exp_z($p_z, \@orders_z);
                    if ($max_exp > 1) {
                        $class_key //= register_class(\@t_list);
                        push @wieferich_primes, [Rmpz_init_set($p_z), $max_exp, $combined_order, $class_key];
                    }
                }
            }
        }
    }

    # ---- terminal prime search ------------------------------------------------
    #
    # Find all primes q in [$start, $hi] along the progression $start + j * $step
    # such that n = $mult * q is a strong pseudoprime to all bases (so q | b_i^($mult - 1) - 1),
    # q belongs to the active class, and q does not divide $wief_mult.

    my sub emit_terminal ($mult, $q_z) {
        Rmpz_mul($term_n, $mult, $q_z);
        record($term_n);
    }

    my sub scan_terminal ($mult, $start, $hi, $wief_mult, $has_wief_mult) {
        Rmpz_sub($diff, $hi, $start);
        Rmpz_fdiv_q($diff, $diff, $step);
        my $num_steps = Rmpz_fits_ulong_p($diff) ? Rmpz_get_ui($diff) + 1 : UV_MAX_32;

        Rmpz_sub_ui($exp_d, $mult, 1);    # D = mult - 1

        # When the progression has many candidates and G = gcd_i(b_i^D - 1) is compact,
        # factor G directly instead of stepping through the entire progression.
        my $d_bits = Rmpz_sizeinbase($exp_d, 2);
        if ($num_steps >= 16 && $d_bits <= 22) {
            my $d_uv = Rmpz_get_ui($exp_d);
            if ($num_steps > 8 + $d_uv / 30) {
                my $allow_gcd = 1;
                if ($num_bases == 1 && $d_uv * (Rmpz_sizeinbase($bases[0], 2) - 1) > 200) {
                    $allow_gcd = 0;
                }

                if ($allow_gcd) {
                    Rmpz_pow_ui($gcd_val, $bases[0], $d_uv);
                    Rmpz_sub_ui($gcd_val, $gcd_val, 1);
                    for my $i (1 .. $#bases) {
                        last if Rmpz_cmp_ui($gcd_val, 1) == 0;
                        Rmpz_pow_ui($factor_z, $bases[$i], $d_uv);
                        Rmpz_sub_ui($factor_z, $factor_z, 1);
                        Rmpz_gcd($gcd_val, $gcd_val, $factor_z);
                    }

                    if (Rmpz_sizeinbase($gcd_val, 2) <= 192) {
                        return if Rmpz_cmp_ui($gcd_val, 1) == 0;

                        my %seen_factor;
                        for my $q_str (Math::Prime::Util::GMP::factor(Rmpz_get_str($gcd_val, 10))) {
                            next if $seen_factor{$q_str}++;
                            Rmpz_set_str($factor_z, "$q_str", 10);
                            next if Rmpz_cmp($factor_z, $start) < 0;
                            next if Rmpz_cmp($factor_z, $hi) > 0;
                            Rmpz_sub($divisor, $factor_z, $start);
                            next if !Rmpz_divisible_p($divisor, $step);
                            next if $has_wief_mult && Rmpz_divisible_p($wief_mult, $factor_z);
                            next if !in_active_class_z($factor_z);
                            emit_terminal($mult, $factor_z);
                        }
                        return;
                    }
                }
            }
        }

        # Fast native 32-bit UV walk when D, hi, and step all fit in 32-bit unsigned long.
        if (   Rmpz_fits_ulong_p($exp_d)
            && Rmpz_fits_ulong_p($hi)
            && Rmpz_fits_ulong_p($step)) {
            my ($cand, $hi_uv, $step_uv, $d_uv) =
              (Rmpz_get_ui($start), Rmpz_get_ui($hi), Rmpz_get_ui($step), Rmpz_get_ui($exp_d));

          CAND_UV: while ($cand <= $hi_uv) {
                my $is_fermat = 1;
                for my $base (@bases) {
                    my $b_mod = Rmpz_fdiv_ui($base, $cand);
                    if ($b_mod == 0 || powmod($b_mod, $d_uv, $cand) != 1) {
                        $is_fermat = 0;
                        last;
                    }
                }
                if (   $is_fermat
                    && is_prime($cand)
                    && in_active_class_uv($cand)
                    && !($has_wief_mult && Rmpz_divisible_ui_p($wief_mult, $cand))) {
                    Rmpz_set_ui($factor_z, $cand);
                    emit_terminal($mult, $factor_z);
                }
                last if $hi_uv - $cand < $step_uv;
                $cand += $step_uv;
            }
            return;
        }

        # Arbitrary-precision walk using Math::GMPz.
        Rmpz_set($factor_z, $start);
        while (Rmpz_cmp($factor_z, $hi) <= 0) {
            my $is_fermat = 1;
            for my $base (@bases) {
                Rmpz_powm($rem_mod, $base, $exp_d, $factor_z);
                if (Rmpz_cmp_ui($rem_mod, 1) != 0) {
                    $is_fermat = 0;
                    last;
                }
            }
            if (   $is_fermat
                && is_prime_z($factor_z)
                && !($has_wief_mult && Rmpz_divisible_p($wief_mult, $factor_z))
                && in_active_class_z($factor_z)) {
                emit_terminal($mult, $factor_z);
            }
            Rmpz_add($factor_z, $factor_z, $step);
        }
    }

    # ---- search one (class, Wieferich-prefix) combination ---------------------
    #
    # Find all n = $wief_mult * q in [$lower_floor, $upper] within $class_key, where
    # $wief_mult has $num_wief_primes distinct Wieferich prime factors (all e >= 2),
    # $base_lcm = lcm_{p | $wief_mult}(z_p), and q is a squarefree product of
    # $rem_count = $k - $num_wief_primes distinct primes of $class_key coprime to $wief_mult.

    my sub search_combination ($class_key, $lower_floor, $wief_mult, $base_lcm, $num_wief_primes) {
        my $rem_count = $k - $num_wief_primes;
        return if $rem_count < 0;
        return if Rmpz_cmp($wief_mult, $upper) > 0;

        Rmpz_gcd($tmp, $wief_mult, $base_lcm);
        return if Rmpz_cmp_ui($tmp, 1) != 0;

        # All k distinct prime factors are already supplied by $wief_mult.
        if ($rem_count == 0) {
            record($wief_mult);
            return;
        }

        my $has_wief_mult = (Rmpz_cmp_ui($wief_mult, 1) > 0) ? 1 : 0;

        # Only one terminal prime q remains: n = $wief_mult * q.
        if ($rem_count == 1) {
            my ($q_max, $q_min, $lower_q) = ($tmp, $tmp2, $tmp3);

            Rmpz_fdiv_q($q_max, $upper, $wief_mult);
            Rmpz_set_ui($q_min, 3);

            if (Rmpz_cmp($lower_floor, $wief_mult) > 0) {
                Rmpz_cdiv_q($lower_q, $lower_floor, $wief_mult);
                Rmpz_set($q_min, $lower_q) if Rmpz_cmp($lower_q, $q_min) > 0;
            }
            return if Rmpz_cmp($q_min, $q_max) > 0;

            inv_mod($start_q, $wief_mult, $base_lcm) or return;
            return if Rmpz_cmp($start_q, $q_max) > 0;

            # Enforce odd q: if modulus is odd, double the step so $start_q stays odd.
            if (Rmpz_tstbit($base_lcm, 0)) {
                Rmpz_add($start_q, $start_q, $base_lcm) if !Rmpz_tstbit($start_q, 0);
                Rmpz_mul_2exp($step, $base_lcm, 1);
            }
            else {
                Rmpz_set($step, $base_lcm);
            }

            if (Rmpz_cmp($start_q, $q_min) < 0) {
                Rmpz_sub($order_odd, $q_min, $start_q);
                Rmpz_cdiv_q($order_odd, $order_odd, $step);
                Rmpz_addmul($start_q, $order_odd, $step);
            }
            return if Rmpz_cmp($start_q, $q_max) > 0;

            scan_terminal($wief_mult, $start_q, $q_max, $wief_mult, $has_wief_mult);
            return;
        }

        # $rem_count >= 2: generate primes of $class_key lazily via next_prime.
        my (@class_primes, @class_orders);
        my $cur_p     = 2;
        my $cur_p_z   = undef;
        my $next_z    = Rmpz_init();
        my $exhausted = 0;

        my sub ensure_prime ($idx, $cap_uv = undef, $cap_z = undef, $is_global_max = 0) {
            return 1 if $idx <= $#class_primes;
            return 0 if $exhausted;

            while ($#class_primes < $idx) {
                if (!defined $cur_p_z) {
                    my $np = next_prime($cur_p);
                    if (!ref($np) && $np <= UV_MAX_32) {
                        if (defined($cap_uv) && $np > $cap_uv) {
                            $exhausted = 1 if $is_global_max;
                            return 0;
                        }
                        if (defined $cap_z) {
                            Rmpz_set_ui($exp_d, $np);
                            if (Rmpz_cmp($exp_d, $cap_z) > 0) {
                                $exhausted = 1 if $is_global_max;
                                return 0;
                            }
                        }
                        $cur_p = $np;

                        next if !in_active_class_uv($cur_p);
                        next
                          if $has_wief_mult
                          && (Rmpz_divisible_ui_p($wief_mult, $cur_p) || Rmpz_divisible_ui_p($base_lcm, $cur_p));

                        my $z_p = Rmpz_init_set_ui(1);
                        for my $base (@bases) {
                            my $b_mod = Rmpz_fdiv_ui($base, $cur_p);
                            my $ord   = znorder($b_mod, $cur_p);
                            Rmpz_lcm_ui($z_p, $z_p, $ord);
                        }

                        # Since n/p == 1 (mod z_p) and n/p > 1, we must have n >= p * (z_p + 1).
                        Rmpz_add_ui($exp_d, $z_p, 1);
                        Rmpz_mul_ui($exp_d, $exp_d, $cur_p);
                        next if Rmpz_cmp($exp_d, $upper) > 0;

                        push @class_primes, $cur_p;
                        push @class_orders, $z_p;
                        next;
                    }

                    if (defined $cap_uv) {
                        $exhausted = 1 if $is_global_max;
                        return 0;
                    }
                    Rmpz_set_str($next_z, "$np", 10);
                    if (defined($cap_z) && Rmpz_cmp($next_z, $cap_z) > 0) {
                        $exhausted = 1 if $is_global_max;
                        return 0;
                    }
                    $cur_p_z = Rmpz_init_set($next_z);
                }
                else {
                    Rmpz_set_str($next_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($cur_p_z, 10)), 10);
                    if (defined $cap_uv) {
                        $exhausted = 1 if $is_global_max;
                        return 0;
                    }
                    if (defined($cap_z) && Rmpz_cmp($next_z, $cap_z) > 0) {
                        $exhausted = 1 if $is_global_max;
                        return 0;
                    }
                    Rmpz_set($cur_p_z, $next_z);
                }

                next if !in_active_class_z($cur_p_z);
                next
                  if $has_wief_mult
                  && (Rmpz_divisible_p($wief_mult, $cur_p_z) || Rmpz_divisible_p($base_lcm, $cur_p_z));

                my $z_p   = Rmpz_init_set_ui(1);
                my $p_str = Rmpz_get_str($cur_p_z, 10);
                for my $base (@bases) {
                    my $ord_str = Math::Prime::Util::GMP::znorder(Rmpz_get_str($base, 10), $p_str);
                    Rmpz_set_str($exp_d, "$ord_str", 10);
                    Rmpz_lcm($z_p, $z_p, $exp_d);
                }

                Rmpz_add_ui($exp_d, $z_p, 1);
                Rmpz_mul($exp_d, $exp_d, $cur_p_z);
                next if Rmpz_cmp($exp_d, $upper) > 0;

                push @class_primes, Rmpz_init_set($cur_p_z);
                push @class_orders, $z_p;
            }

            return 1;
        }

        # $prefix[j] = $wief_mult * (product of the j smallest valid primes in this class).
        my @prefix = (Rmpz_init_set($wief_mult));
        for my $j (1 .. $rem_count) {
            Rmpz_fdiv_q($tmp, $upper, $prefix[$j - 1]);
            Rmpz_root($tmp, $tmp, $rem_count - $j + 1);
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
            return if Rmpz_cmp($prod, $upper) > 0;
            push @prefix, $prod;
        }

        my $eff_lower     = Rmpz_init_set($lower_floor);
        my $lower_matters = (Rmpz_cmp($eff_lower, $prefix[$rem_count]) > 0) ? 1 : 0;
        Rmpz_set($eff_lower, $prefix[$rem_count]) if !$lower_matters;

        # Upper bound on any non-terminal prime of the class.
        my $max_nonterm_p = Rmpz_init_set_ui(3);
        for my $depth (0 .. $rem_count - 2) {
            Rmpz_fdiv_q($tmp, $upper, $prefix[$depth]);
            Rmpz_root($tmp, $tmp, $rem_count - $depth);
            Rmpz_set($max_nonterm_p, $tmp) if Rmpz_cmp($tmp, $max_nonterm_p) > 0;
        }
        my $max_nonterm_uv = Rmpz_fits_ulong_p($max_nonterm_p) ? Rmpz_get_ui($max_nonterm_p) : undef;

        # Preallocated per-depth state arrays
        my @depth_mult  = map { Rmpz_init() } 0 .. $rem_count;
        my @depth_lcm   = map { Rmpz_init() } 0 .. $rem_count;
        my @depth_qmax  = map { Rmpz_init() } 0 .. $rem_count;
        my @depth_qmin  = map { Rmpz_init() } 0 .. $rem_count;
        my @depth_lower = map { Rmpz_init() } 0 .. $rem_count;
        Rmpz_set($depth_mult[0], $wief_mult);
        Rmpz_set($depth_lcm[0],  $base_lcm);

        my $dfs = sub ($depth, $start_idx, $rem) {
            my $m       = $depth_mult[$depth];
            my $lcm     = $depth_lcm[$depth];
            my $q_max   = $depth_qmax[$depth];
            my $q_min   = $depth_qmin[$depth];
            my $lower_q = $depth_lower[$depth];

            Rmpz_fdiv_q($q_max, $upper, $m);

            # Next prime p satisfies p^rem <= q_max.
            Rmpz_root($tmp, $q_max, $rem);
            my $hi_z  = Rmpz_init_set($tmp);
            my $hi_uv = Rmpz_fits_ulong_p($hi_z) ? Rmpz_get_ui($hi_z) : undef;

            return if !ensure_prime($start_idx, $hi_uv, $hi_z);
            my $lo = $class_primes[$start_idx];
            return if (!ref($lo) ? (defined($hi_uv) && $lo > $hi_uv) : (Rmpz_cmp($lo, $hi_z) > 0));

            # Tight cofactor lower bound from the next $rem primes of the class.
            if (!ref($lo)) {
                Rmpz_set_ui($q_min, $lo);
            }
            else {
                Rmpz_set($q_min, $lo);
            }
            for my $offset (1 .. $rem - 1) {
                my $idx = $start_idx + $offset;
                if (ensure_prime($idx, $max_nonterm_uv, $max_nonterm_p, 1)) {
                    my $pk = $class_primes[$idx];
                    if (!ref($pk)) {
                        Rmpz_mul_ui($q_min, $q_min, $pk);
                    }
                    else {
                        Rmpz_mul($q_min, $q_min, $pk);
                    }
                }
                else {
                    Rmpz_add_ui($tmp, $max_nonterm_p, 1);
                    Rmpz_mul($q_min, $q_min, $tmp);
                }
                return if Rmpz_cmp($q_min, $q_max) > 0;
            }

            if ($lower_matters) {
                Rmpz_cdiv_q($lower_q, $eff_lower, $m);
                if (Rmpz_cmp($lower_q, $q_min) > 0) {
                    Rmpz_set($q_min, $lower_q);
                    return if Rmpz_cmp($q_min, $q_max) > 0;
                }
            }

            # Forced completion: q = first_cand + t * lcm must satisfy m * q == 1 (mod lcm).
            # When few candidates remain, factor them directly instead of branching further.
            if (Rmpz_cmp_ui($lcm, 1) > 0) {
                Rmpz_invert($first_cand, $m, $lcm) or die "Internal error: modular inverse missing\n";

                if (Rmpz_cmp($first_cand, $q_min) < 0) {
                    Rmpz_sub($tmp, $q_min, $first_cand);
                    Rmpz_cdiv_q($tmp, $tmp, $lcm);
                    Rmpz_addmul($first_cand, $tmp, $lcm);
                }
                return if Rmpz_cmp($first_cand, $q_max) > 0;

                Rmpz_sub($tmp, $q_max, $first_cand);
                Rmpz_fdiv_q($tmp, $tmp, $lcm);

                if (Rmpz_fits_slong_p($tmp) && Rmpz_sizeinbase($q_max, 2) <= FORCE_BITS) {
                    my $cand_count = Rmpz_get_ui($tmp) + 1;

                    my $threshold = FORCE_COUNT;
                    if (FORCE_RATIO > 0) {
                        my $lo_val = !ref($lo)       ? $lo    : Rmpz_get_d($lo);
                        my $hi_val = defined($hi_uv) ? $hi_uv : Rmpz_get_d($hi_z);
                        my $est_primes =
                          $hi_val > $lo_val
                          ? ($hi_val / log($hi_val) - $lo_val / log($lo_val > 2 ? $lo_val : 3))
                          : 1;
                        $est_primes = 1 if $est_primes < 1;
                        my $cost_thr = FORCE_RATIO * $est_primes;
                        $threshold = $cost_thr if $cost_thr > $threshold;
                    }

                    if ($cand_count <= $threshold) {
                        Rmpz_set($cand_q, $first_cand);
                        my $lo_str = !ref($lo) ? $lo : Rmpz_get_str($lo, 10);

                        while (Rmpz_cmp($cand_q, $q_max) <= 0) {
                            my $q_str = Rmpz_fits_ulong_p($cand_q) ? Rmpz_get_ui($cand_q) : Rmpz_get_str($cand_q, 10);

                            if (is_rough($q_str, $lo_str)) {
                                my $pass = 1;
                                if ($rem > 1) {
                                    Rmpz_mul($cand_n, $m, $cand_q);
                                    Rmpz_sub_ui($n_minus_1, $cand_n, 1);
                                    Rmpz_powm($rem_mod, $bases[0], $n_minus_1, $cand_n);
                                    $pass = 0 if Rmpz_cmp_ui($rem_mod, 1) != 0;
                                    $pass = 0 if $pass && !is_almost_prime($rem, $q_str);
                                }
                                else {
                                    $pass = 0 if !is_prime($q_str);
                                }

                                if ($pass) {
                                    my @factors = ($rem == 1) ? ([$q_str, 1]) : factor_exp($q_str);
                                    if (@factors == $rem) {
                                        Rmpz_set_str($tmp3, "$factors[0][0]", 10);
                                        if (!ref($lo) ? (Rmpz_cmp_ui($tmp3, $lo) >= 0) : (Rmpz_cmp($tmp3, $lo) >= 0)) {
                                            my $ok = 1;
                                            Rmpz_mul($cand_n, $m, $cand_q);
                                            Rmpz_sub_ui($n_minus_1, $cand_n, 1);
                                          FACTOR_CHECK: for my $pe (@factors) {
                                                my ($prime_str, $exp) = @$pe;
                                                if ($exp != 1) {
                                                    $ok = 0;
                                                    last;
                                                }
                                                Rmpz_set_str($tmp3, "$prime_str", 10);
                                                if ($has_wief_mult && Rmpz_divisible_p($wief_mult, $tmp3)) {
                                                    $ok = 0;
                                                    last;
                                                }
                                                if (!in_active_class_z($tmp3)) {
                                                    $ok = 0;
                                                    last;
                                                }
                                                for my $base (@bases) {
                                                    Rmpz_powm($rem_mod, $base, $n_minus_1, $tmp3);
                                                    if (Rmpz_cmp_ui($rem_mod, 1) != 0) {
                                                        $ok = 0;
                                                        last FACTOR_CHECK;
                                                    }
                                                }
                                            }
                                            record($cand_n) if $ok;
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

            # Standard recursive branching when more than two primes remain.
            if ($rem > 2) {
                my $child_m   = $depth_mult[$depth + 1];
                my $child_lcm = $depth_lcm[$depth + 1];

                for (my $i = $start_idx ; ; ++$i) {
                    last if !ensure_prime($i, $hi_uv, $hi_z);
                    my $p = $class_primes[$i];
                    last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_z) > 0));
                    my $z_p = $class_orders[$i];

                    # No prime dividing m may divide z_p (since z_p | n - 1).
                    Rmpz_gcd($tmp, $m, $z_p);
                    next if Rmpz_cmp_ui($tmp, 1) != 0;

                    Rmpz_lcm($child_lcm, $lcm, $z_p);
                    next if Rmpz_cmp($child_lcm, $upper) >= 0;

                    if (!ref($p)) {
                        Rmpz_mul_ui($child_m, $m, $p);
                    }
                    else {
                        Rmpz_mul($child_m, $m, $p);
                    }
                    __SUB__->($depth + 1, $i + 1, $rem - 1);
                }
                return;
            }

            # Two primes remain (p and terminal prime q): solve q == (m*p)^(-1) mod lcm(lcm, z_p).
            for (my $i = $start_idx ; ; ++$i) {
                last if !ensure_prime($i, $hi_uv, $hi_z);
                my $p = $class_primes[$i];
                last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_z) > 0));

                Rmpz_lcm($next_lcm, $lcm, $class_orders[$i]);
                if (!ref($p)) {
                    Rmpz_mul_ui($next_mult, $m, $p);
                }
                else {
                    Rmpz_mul($next_mult, $m, $p);
                }

                # Inverse exists iff gcd(m, z_p) == 1.
                inv_mod($start_q, $next_mult, $next_lcm) or next;

                if (!ref($p)) {
                    Rmpz_fdiv_q_ui($q_hi, $q_max, $p);
                }
                else {
                    Rmpz_fdiv_q($q_hi, $q_max, $p);
                }
                next if Rmpz_cmp($start_q, $q_hi) > 0;

                if (Rmpz_tstbit($next_lcm, 0)) {
                    Rmpz_add($start_q, $start_q, $next_lcm) if !Rmpz_tstbit($start_q, 0);
                    Rmpz_mul_2exp($step, $next_lcm, 1);
                }
                else {
                    Rmpz_set($step, $next_lcm);
                }

                if (!ref($p)) {
                    Rmpz_set_ui($q_lo, $p);
                    Rmpz_add_ui($q_lo, $q_lo, 2);
                }
                else {
                    Rmpz_add_ui($q_lo, $p, 2);
                }

                if ($lower_matters) {
                    if (!ref($p)) {
                        Rmpz_cdiv_q_ui($tmp2, $lower_q, $p);
                    }
                    else {
                        Rmpz_cdiv_q($tmp2, $lower_q, $p);
                    }
                    Rmpz_set($q_lo, $tmp2) if Rmpz_cmp($tmp2, $q_lo) > 0;
                }

                if (Rmpz_cmp($start_q, $q_lo) < 0) {
                    Rmpz_sub($tmp2, $q_lo, $start_q);
                    Rmpz_cdiv_q($tmp2, $tmp2, $step);
                    Rmpz_addmul($start_q, $tmp2, $step);
                }
                next if Rmpz_cmp($start_q, $q_hi) > 0;

                scan_terminal($next_mult, $start_q, $q_hi, $wief_mult, $has_wief_mult);
            }
        };

        $dfs->(0, 0, $rem_count);
    }

    # ---- search an entire 2-adic class ----------------------------------------

    my $one = Rmpz_init_set_ui(1);

    my sub search_class ($class_key, $eff_lower) {

        # 1) Squarefree candidates in this class.
        search_combination($class_key, $eff_lower, $one, $one, 0);

        # 2) Non-squarefree candidates built from simultaneous Wieferich prime powers w^e (e >= 2).
        my @wief_combos = ([$one, $one, 0]);
        for my $w (@wieferich_primes) {
            my ($p, $max_exp, $z_p, $w_key) = @$w;
            next if $w_key ne $class_key;

            my @extended;
            for my $combo (@wief_combos) {
                my ($prev_mult, $prev_lcm, $prev_count) = @$combo;
                next if $prev_count + 1 > $k;
                for my $exp (2 .. $max_exp) {
                    my $new_mult = Rmpz_init();
                    if (!ref($p)) {
                        Rmpz_ui_pow_ui($new_mult, $p, $exp);
                    }
                    else {
                        Rmpz_pow_ui($new_mult, $p, $exp);
                    }
                    Rmpz_mul($new_mult, $new_mult, $prev_mult);
                    last if Rmpz_cmp($new_mult, $upper) > 0;

                    my $new_lcm = Rmpz_init();
                    Rmpz_lcm($new_lcm, $z_p, $prev_lcm);
                    push @extended, [$new_mult, $new_lcm, $prev_count + 1];
                }
            }
            push @wief_combos, @extended;
        }

        shift @wief_combos;    # Skip the squarefree base entry already searched above.
        for my $combo (@wief_combos) {
            search_combination($class_key, $eff_lower, @$combo);
        }
    }

    # ---- main entry point -----------------------------------------------------

    if ($k == 1) {

        # For k = 1, n = p^e (e >= 2) must be a simultaneous Wieferich prime power.
        my $wief_limit = Rmpz_init();
        Rmpz_sqrt($wief_limit, $upper);
        scan_wieferich_and_classes($wief_limit, undef);

        for my $w (@wieferich_primes) {
            my ($p, $max_exp) = @$w;
            for my $exp (2 .. $max_exp) {
                if (!ref($p)) {
                    Rmpz_ui_pow_ui($tmp, $p, $exp);
                }
                else {
                    Rmpz_pow_ui($tmp, $p, $exp);
                }
                last if Rmpz_cmp($tmp, $upper) > 0;
                record($tmp);
            }
        }
    }
    else {
        # $min_prod[j] = product of the j smallest odd primes not dividing any base.
        my @min_prod = (Rmpz_init_set_ui(1));
        {
            my $p   = 2;
            my $p_z = undef;
            for my $j (1 .. $k) {
                my $prod = Rmpz_init();
                while (1) {
                    if (!defined $p_z) {
                        my $np = next_prime($p);
                        if (!ref($np) && $np <= UV_MAX_32) {
                            $p = $np;
                            next if divides_any_base_uv($p);
                            Rmpz_mul_ui($prod, $min_prod[$j - 1], $p);
                            last;
                        }
                        $p_z = Rmpz_init_set_str("$np", 10);
                    }
                    else {
                        Rmpz_set_str($p_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_z, 10)), 10);
                    }
                    next if divides_any_base_z($p_z);
                    Rmpz_mul($prod, $min_prod[$j - 1], $p_z);
                    last;
                }
                return [] if Rmpz_cmp($prod, $upper) > 0;
                push @min_prod, $prod;
            }
        }

        my $eff_lower = Rmpz_init_set($lower_orig);
        Rmpz_set($eff_lower, $min_prod[$k]) if Rmpz_cmp($eff_lower, $min_prod[$k]) < 0;
        return []                           if Rmpz_cmp($eff_lower, $upper) > 0;

        my $upper_bits = Rmpz_sizeinbase($upper, 2);

        # Any Wieferich factor w^e (e >= 2) satisfies w^2 * $min_prod[k - 1] <= B.
        my $wief_limit = Rmpz_init();
        Rmpz_fdiv_q($wief_limit, $upper, $min_prod[$k - 1]);
        Rmpz_sqrt($wief_limit, $wief_limit);

        if ($num_bases == 1) {
            scan_wieferich_and_classes($wief_limit, undef);
            for (my $t = 0 ; $t * $k < $upper_bits ; ++$t) {
                register_class([$t]);
            }
        }
        else {
            # Every squarefree solution has its smallest prime <= B^(1/k).
            my $class_limit = Rmpz_init();
            Rmpz_root($class_limit, $upper, $k);
            scan_wieferich_and_classes($wief_limit, $class_limit);
        }

        my @sorted_keys = sort { $class_max_t{$a} <=> $class_max_t{$b} || $a cmp $b } keys %class_tuples;

        for my $class_key (@sorted_keys) {
            last if $class_max_t{$class_key} * $k >= $upper_bits;

            my @t_vec = @{$class_tuples{$class_key}};
            @class_exp_shift  = map { $_ == 0 ? 0 : $_ - 1 } @t_vec;
            @class_target_rem = map { $_ == 0 ? 1 : -1 } @t_vec;
            $max_exp_shift    = max(@class_exp_shift);

            search_class($class_key, $eff_lower);
        }
    }

    @found = sort { Rmpz_cmp($a, $b) } @found;
    return \@found;
}

# Example: strong pseudoprimes to base 7 with 2 distinct prime factors in [1, 10000]
for my $term (@{strong_fermat_psp_range([7], 2, 1, 10000)}) {
    say $term;
}
