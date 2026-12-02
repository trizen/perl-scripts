#!/usr/bin/env perl

# Generate all Carmichael numbers (OEIS A002997) with n distinct prime factors
# in the inclusive interval [A, B] that are also strong Fermat pseudoprimes
# to a given integer base.
#
# Requires Math::Prime::Util >= 0.74, Math::Prime::Util::GMP, and Math::GMPz.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(
  divisors
  factor_exp
  is_almost_prime
  is_prime
  is_rough
  mulmod
  powmod
  primes
  valuation
);
use Math::Prime::Util::GMP ();

# ---------------------------------------------------------------------------
# Small GMP helpers
# ---------------------------------------------------------------------------

sub z_from_dec ($value) {
    my $z = Rmpz_init();
    Rmpz_set_str($z, "$value", 10);
    return $z;
}

sub z_string ($z) {
    return Rmpz_get_str($z, 10);
}

sub parse_nonnegative_native ($name, $value) {
    die "$name must be a non-negative integer\n"
      if !defined($value) || "$value" !~ /\A\d+\z/;

    my $z = z_from_dec($value);
    die "$name is too large for a native unsigned integer\n"
      if !Rmpz_fits_ulong_p($z);

    return Rmpz_get_ui($z);
}

# ---------------------------------------------------------------------------
# Generate all k-factor Carmichael strong pseudoprimes to $base in [A, B].
# ---------------------------------------------------------------------------

sub generate_carmichael_spsp ($A_input, $B_input, $k_input, $base_input = 2, %opt) {

    die "A must be a decimal integer\n"
      if !defined($A_input) || "$A_input" !~ /\A[+-]?\d+\z/;
    die "B must be a decimal integer\n"
      if !defined($B_input) || "$B_input" !~ /\A[+-]?\d+\z/;
    die "base must be a decimal integer\n"
      if !defined($base_input) || "$base_input" !~ /\A[+-]?\d+\z/;
    die "k must be an integer >= 3\n"
      if !defined($k_input) || "$k_input" !~ /\A\d+\z/;

    my $k_z = z_from_dec($k_input);
    die "k is too large for native indexing\n"
      if !Rmpz_fits_ulong_p($k_z);
    my $k = Rmpz_get_ui($k_z);
    die "k must be an integer >= 3\n" if $k < 3;

    my $force_bits  = parse_nonnegative_native('--force-bits',  $opt{force_bits}  // 64);
    my $force_count = parse_nonnegative_native('--force-count', $opt{force_count} // 16);
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $step_div    = parse_nonnegative_native('--step-div', $opt{step_div} // 64);
    my $verbose     = $opt{verbose} // 0;

    die "--force-ratio must be a non-negative number\n"
      if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;

    my $started = time();

    (my $A_str    = "$A_input")    =~ s/\A\+//;
    (my $B_str    = "$B_input")    =~ s/\A\+//;
    (my $base_str = "$base_input") =~ s/\A\+//;

    my $A      = z_from_dec($A_str);
    my $B      = z_from_dec($B_str);
    my $base_z = z_from_dec($base_str);

    my @results;
    return \@results if Rmpz_cmp($A, $B) > 0;
    return \@results if Rmpz_sgn($base_z) == 0;

    my $is_base2 = (Rmpz_cmp_ui($base_z, 2) == 0) ? 1 : 0;
    my $NULL     = $Math::GMPz::NULL;

    # Packed prime tables per 2-adic order class t = v_2(ord_p(base)).
    # Stored as 32-bit unsigned ints while <= 2^32 - 1, upgraded to 64-bit if needed.
    my @class_primes;
    my $have_primes  = 2;
    my $record_bytes = 4;
    my $pack_fmt     = 'L<';
    my $unpack_fmt   = 'L<';
    my $prime_chunk  = 1_000_000;

    my $cur_t = 0;

    # Reusable GMP scratch registers
    my ($tmp1, $tmp2, $tmp3, $inv, $cand, $n_minus_1, $prod, $chk1, $chk2) =
      map { Rmpz_init() } 1 .. 9;
    my ($L2, $M2, $H, $LO, $M2M1, $TT, $NN) =
      map { Rmpz_init() } 1 .. 7;

    my ($visited_nodes, $tail_nodes, $forced_nodes, $factorizations) = (0) x 4;

    my sub upgrade_prime_tables () {
        return if $record_bytes == 8;

        for my $t (0 .. $#class_primes) {
            my $old_p = $class_primes[$t] // '';
            my $count = int(length($old_p) / 4);
            my $new_p = '';

            for (my $off = 0 ; $off < $count ; $off += 100_000) {
                my $take = $count - $off;
                $take = 100_000 if $take > 100_000;
                my @p = unpack('L<*', substr($old_p, $off * 4, $take * 4));
                $new_p .= pack('Q<*', @p);
            }

            $class_primes[$t] = $new_p;
        }

        $record_bytes = 8;
        $pack_fmt     = 'Q<';
        $unpack_fmt   = 'Q<';
    }

    my sub prime_at ($t, $i) {
        return unpack($unpack_fmt, substr($class_primes[$t], $i * $record_bytes, $record_bytes));
    }

    my sub class_size ($t) {
        return defined($class_primes[$t]) ? int(length($class_primes[$t]) / $record_bytes) : 0;
    }

    my sub mpz_is_prime ($z) {
        return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
    }

    # Check whether odd prime p satisfies v_2(ord_p(base)) == $cur_t.
    my sub in_class_ui ($p) {
        if ($is_base2) {
            my $m8 = $p & 7;
            return ($cur_t == 1 ? 1 : 0) if $m8 == 3;
            return ($cur_t == 2 ? 1 : 0) if $m8 == 5;
            return ($cur_t == 0 ? 1 : 0) if $m8 == 7;

            my $v = valuation($p - 1, 2);
            if ($cur_t == 0) {
                return powmod(2, ($p - 1) >> $v, $p) == 1 ? 1 : 0;
            }
            return 0 if $v < $cur_t;
            return powmod(2, ($p - 1) >> ($v - $cur_t + 1), $p) == $p - 1 ? 1 : 0;
        }

        my $bp = Rmpz_fdiv_ui($base_z, $p);
        return 0 if $bp == 0;

        my $v = valuation($p - 1, 2);
        if ($cur_t == 0) {
            return powmod($bp, ($p - 1) >> $v, $p) == 1 ? 1 : 0;
        }
        return 0 if $v < $cur_t;
        return powmod($bp, ($p - 1) >> ($v - $cur_t + 1), $p) == $p - 1 ? 1 : 0;
    }

    my sub in_class_mpz ($z) {
        if ($is_base2) {
            my $m8 = Rmpz_fdiv_ui($z, 8);
            return ($cur_t == 1 ? 1 : 0) if $m8 == 3;
            return ($cur_t == 2 ? 1 : 0) if $m8 == 5;
            return ($cur_t == 0 ? 1 : 0) if $m8 == 7;
        }
        else {
            return 0 if Rmpz_divisible_p($base_z, $z);
        }

        Rmpz_sub_ui($chk1, $z, 1);
        my $v = Rmpz_scan1($chk1, 0);
        if ($cur_t == 0) {
            Rmpz_fdiv_q_2exp($chk1, $chk1, $v);
            Rmpz_powm($chk2, $base_z, $chk1, $z);
            return Rmpz_cmp_ui($chk2, 1) == 0 ? 1 : 0;
        }
        return 0 if $v < $cur_t;
        Rmpz_fdiv_q_2exp($chk1, $chk1, $v - $cur_t + 1);
        Rmpz_powm($chk2, $base_z, $chk1, $z);
        Rmpz_add_ui($chk2, $chk2, 1);
        return Rmpz_cmp($chk2, $z) == 0 ? 1 : 0;
    }

    # Extend packed prime tables up to $limit without factoring p - 1.
    my sub extend_primes ($limit) {
        return if $limit <= $have_primes;

        for (my $lo = $have_primes + 1 ; $lo <= $limit ; $lo += $prime_chunk) {
            my $hi = $lo + $prime_chunk - 1;
            $hi = $limit if $hi > $limit;
            upgrade_prime_tables() if $hi > 0xffffffff && $record_bytes == 4;

            my $list = primes($lo, $hi);
            my %new_p;

            if ($is_base2) {
                foreach my $p (@$list) {
                    my $m8 = $p & 7;
                    my $t;
                    if    ($m8 == 3) { $t = 1 }
                    elsif ($m8 == 5) { $t = 2 }
                    elsif ($m8 == 7) { $t = 0 }
                    else {
                        my $pm1 = $p - 1;
                        my $v   = valuation($pm1, 2);
                        my $x   = powmod(2, $pm1 >> $v, $p);
                        if ($x == 1) {
                            $t = 0;
                        }
                        else {
                            $t = 1;
                            while ($x != $pm1) {
                                $x = mulmod($x, $x, $p);
                                ++$t;
                            }
                        }
                    }
                    $new_p{$t} .= pack($pack_fmt, $p);
                }
            }
            else {
                foreach my $p (@$list) {
                    my $bp = Rmpz_fdiv_ui($base_z, $p);
                    next if $bp == 0;

                    my $pm1 = $p - 1;
                    my $v   = valuation($pm1, 2);
                    my $x   = powmod($bp, $pm1 >> $v, $p);
                    my $t;
                    if ($x == 1) {
                        $t = 0;
                    }
                    else {
                        $t = 1;
                        while ($x != $pm1) {
                            $x = mulmod($x, $x, $p);
                            ++$t;
                        }
                    }
                    $new_p{$t} .= pack($pack_fmt, $p);
                }
            }

            foreach my $t (keys %new_p) {
                $class_primes[$t] .= $new_p{$t};
            }
        }

        $have_primes = $limit;
    }

    # Prefix products of the first c primes in class t, aborting if > B.
    my sub class_prefix ($t, $c) {
        my @prefix = (Rmpz_init_set_ui(1));
        my $idx    = 0;

        while (@prefix <= $c) {
            my $count = class_size($t);
            while ($idx < $count && @prefix <= $c) {
                my $p = prime_at($t, $idx++);
                my $z = Rmpz_init();
                Rmpz_mul_ui($z, $prefix[-1], $p);
                return if Rmpz_cmp($z, $B) > 0;
                push @prefix, $z;
            }
            last if @prefix > $c;

            # Upper bound on the next required prime: prefix[-1] * p^(c - @prefix + 1) <= B
            my $rem_factors = $c - scalar(@prefix) + 1;
            Rmpz_fdiv_q($tmp1, $B, $prefix[-1]);
            Rmpz_root($tmp1, $tmp1, $rem_factors);
            return if Rmpz_cmp_ui($tmp1, $have_primes) <= 0;

            my $max_needed = Rmpz_fits_ulong_p($tmp1) ? Rmpz_get_ui($tmp1) : ~0;
            my $next       = $have_primes < 16_384    ? 16_384             : $have_primes * 2;
            $next = $max_needed if $next > $max_needed;
            extend_primes($next);
        }

        return \@prefix;
    }

    # Largest non-terminal prime needed in class t given B.
    my sub sieve_for ($prefix, $c) {
        my $limit = Rmpz_init_set_ui(3);

        for my $depth (0 .. $c - 2) {
            Rmpz_fdiv_q($tmp1, $B, $prefix->[$depth]);
            Rmpz_root($tmp1, $tmp1, $c - $depth);
            Rmpz_set($limit, $tmp1) if Rmpz_cmp($tmp1, $limit) > 0;
        }

        die "Range too large for native prime table\n"
          if !Rmpz_fits_ulong_p($limit);

        return Rmpz_get_ui($limit);
    }

    my sub upper_index ($t, $x) {
        my $n = class_size($t);
        my ($lo, $hi) = (0, $n);
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            if   (prime_at($t, $mid) <= $x) { $lo = $mid + 1 }
            else                            { $hi = $mid }
        }
        return $lo - 1;
    }

    my sub search_class ($t, $prefix) {
        return if Rmpz_cmp($prefix->[$k], $B) > 0;

        $cur_t = $t;

        my $min_n     = Rmpz_init_set($A);
        my $A_matters = 1;
        if (Rmpz_cmp($prefix->[$k], $min_n) >= 0) {
            Rmpz_set($min_n, $prefix->[$k]);
            $A_matters = 0;
        }

        my $sieve_max = sieve_for($prefix, $k);
        extend_primes($sieve_max);
        my $nclass = class_size($t);
        return if !$nclass;

        my @M  = map { Rmpz_init() } 0 .. $k;
        my @LL = map { Rmpz_init() } 0 .. $k;
        my @QM = map { Rmpz_init() } 0 .. $k;
        my @QN = map { Rmpz_init() } 0 .. $k;
        my @AQ = map { Rmpz_init() } 0 .. $k;
        Rmpz_set_ui($M[0],  1);
        Rmpz_set_ui($LL[0], 1);

        my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;
        my $sentinel = $sieve_max + 1;

        my $search = sub ($d, $i0, $rem) {
            ++$visited_nodes;

            my $m    = $M[$d];
            my $L    = $LL[$d];
            my $qmax = $QM[$d];
            my $qmin = $QN[$d];
            my $aq   = $AQ[$d];

            Rmpz_fdiv_q($qmax, $B, $m);

            Rmpz_root($tmp1, $qmax, $rem);
            my $hi = Rmpz_get_ui($tmp1);
            $hi = $sieve_max if $hi > $sieve_max;

            my $hi_idx = upper_index($t, $hi);
            return if $hi_idx < $i0;

            my $lo = prime_at($t, $i0);

            Rmpz_set_ui($qmin, 1);
            for my $j (0 .. $rem - 1) {
                my $q = ($i0 + $j < $nclass) ? prime_at($t, $i0 + $j) : $sentinel;
                Rmpz_mul_ui($qmin, $qmin, $q);
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            if ($A_matters) {
                Rmpz_cdiv_q($aq, $min_n, $m);
                if (Rmpz_cmp($aq, $qmin) > 0) {
                    Rmpz_set($qmin, $aq);
                    return if Rmpz_cmp($qmin, $qmax) > 0;
                }
            }

            # ---- Forced completion when rem >= 3 and few candidates remain ----
            if ($rem > 2 && $force_ok && Rmpz_cmp_ui($L, 1) > 0) {
                Rmpz_invert($inv, $m, $L) or return;

                if (Rmpz_cmp($inv, $qmin) < 0) {
                    Rmpz_sub($tmp1, $qmin, $inv);
                    Rmpz_cdiv_q($tmp1, $tmp1, $L);
                    Rmpz_addmul($inv, $tmp1, $L);
                }
                return if Rmpz_cmp($inv, $qmax) > 0;

                Rmpz_sub($tmp1, $qmax, $inv);
                Rmpz_fdiv_q($tmp1, $tmp1, $L);

                if (Rmpz_fits_ulong_p($tmp1) && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {
                    my $cnt = Rmpz_get_ui($tmp1) + 1;
                    my $thr = $force_count;
                    if ($force_ratio > 0) {
                        my $n_est = $hi > $lo ? ($hi / log($hi) - $lo / log($lo > 2 ? $lo : 3)) : 1;
                        $n_est = 1 if $n_est < 1;
                        my $by_cost = $force_ratio * $n_est;
                        $thr = $by_cost if $by_cost > $thr;
                    }

                    if ($cnt <= $thr) {
                        ++$forced_nodes;
                        Rmpz_set($cand, $inv);

                        while (Rmpz_cmp($cand, $qmax) <= 0) {
                            ++$factorizations;
                            my $qs = Rmpz_fits_ulong_p($cand) ? Rmpz_get_ui($cand) : Rmpz_get_str($cand, 10);

                            if (is_rough($qs, $lo) && is_almost_prime($rem, $qs)) {
                                my @f = factor_exp($qs);
                                if (@f == $rem && $f[0][0] >= $lo) {
                                    my $ok = 1;
                                    Rmpz_mul($prod, $m, $cand);
                                    Rmpz_sub_ui($n_minus_1, $prod, 1);

                                    for my $pe (@f) {
                                        my ($s, $e) = @$pe;
                                        if ($e != 1) { $ok = 0; last }
                                        Rmpz_set_str($tmp3, "$s", 10);
                                        Rmpz_sub_ui($tmp2, $tmp3, 1);
                                        if (!Rmpz_divisible_p($n_minus_1, $tmp2) || !in_class_mpz($tmp3)) {
                                            $ok = 0;
                                            last;
                                        }
                                    }
                                    push @results, Rmpz_init_set($prod) if $ok;
                                }
                            }
                            Rmpz_add($cand, $cand, $L);
                        }
                        return;
                    }
                }
            }

            # ---- Ordinary recursion (rem > 2) ----
            if ($rem > 2) {
                my $child_m   = $M[$d + 1];
                my $child_lcm = $LL[$d + 1];
                my $min_full  = Rmpz_init();

                for (my $i = $i0 ; $i <= $hi_idx ; ++$i) {
                    my $p = prime_at($t, $i);
                    last if $p > $hi;

                    my $pm1 = $p - 1;
                    next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

                    Rmpz_lcm_ui($child_lcm, $L, $pm1);
                    next if Rmpz_cmp($child_lcm, $B) >= 0;

                    Rmpz_mul_ui($child_m, $m, $p);

                    # Monotonic lower-bound cutoff for remaining siblings
                    Rmpz_set($min_full, $child_m);
                    for my $j (1 .. $rem - 1) {
                        my $q = ($i + $j < $nclass) ? prime_at($t, $i + $j) : $sentinel;
                        Rmpz_mul_ui($min_full, $min_full, $q);
                    }
                    last if Rmpz_cmp($min_full, $B) > 0;

                    __SUB__->($d + 1, $i + 1, $rem - 1);
                }
                return;
            }

            # ---- Inlined tail: p = p_{k-1} and terminal prime q = p_k ----
            ++$tail_nodes;

            for (my $i = $i0 ; $i <= $hi_idx ; ++$i) {
                my $p = prime_at($t, $i);
                last if $p > $hi;

                my $pm1 = $p - 1;
                Rmpz_lcm_ui($L2, $L, $pm1);
                next if Rmpz_cmp($L2, $B) >= 0;

                Rmpz_mul_ui($M2, $m, $p);

                # Rejects gcd(m, p - 1) != 1 and finds M2^(-1) mod L2 simultaneously
                Rmpz_invert($TT, $M2, $L2) or next;

                Rmpz_fdiv_q_ui($H, $qmax, $p);
                next if Rmpz_cmp($TT, $H) > 0;

                my $next_class_p = ($i + 1 < $nclass) ? prime_at($t, $i + 1) : $sentinel;
                Rmpz_sub_ui($M2M1, $M2, 1);

                # Single candidate in progression
                Rmpz_add($tmp1, $TT, $L2);
                if (Rmpz_cmp($tmp1, $H) > 0) {
                    next if Rmpz_cmp_ui($TT, $next_class_p) < 0;
                    Rmpz_sub_ui($tmp1, $TT, 1);
                    next if !Rmpz_divisible_p($M2M1, $tmp1);
                    Rmpz_mul($NN, $M2, $TT);
                    next if $A_matters && Rmpz_cmp($NN, $min_n) < 0;
                    if (in_class_mpz($TT) && mpz_is_prime($TT)) {
                        push @results, Rmpz_init_set($NN);
                    }
                    next;
                }

                # Korselt proper-divisor bound: (p_k - 1) | (M2 - 1) => p_k <= (M2 + 1) / 2
                Rmpz_add_ui($tmp1, $M2, 1);
                Rmpz_fdiv_q_2exp($tmp1, $tmp1, 1);
                Rmpz_set($H, $tmp1) if Rmpz_cmp($tmp1, $H) < 0;

                Rmpz_set_ui($LO, $next_class_p);
                if ($A_matters) {
                    Rmpz_cdiv_q_ui($tmp1, $aq, $p);
                    Rmpz_set($LO, $tmp1) if Rmpz_cmp($tmp1, $LO) > 0;
                }
                next if Rmpz_cmp($LO, $H) > 0;

                if (Rmpz_cmp($TT, $LO) < 0) {
                    Rmpz_sub($tmp1, $LO, $TT);
                    Rmpz_cdiv_q($tmp1, $tmp1, $L2);
                    Rmpz_addmul($TT, $tmp1, $L2);
                }
                next if Rmpz_cmp($TT, $H) > 0;

                Rmpz_sub($tmp1, $H, $TT);
                Rmpz_fdiv_q($tmp1, $tmp1, $L2);

                my $native = Rmpz_fits_ulong_p($M2M1) && Rmpz_fits_ulong_p($H) && Rmpz_fits_ulong_p($L2);

                if ($native && $step_div > 0 && Rmpz_fits_ulong_p($tmp1) && Rmpz_get_ui($tmp1) >= $step_div) {
                    my ($Hn, $Tn, $Ln, $Mn) = (Rmpz_get_ui($H), Rmpz_get_ui($TT), Rmpz_get_ui($L2), Rmpz_get_ui($M2M1),);

                    # Every prime q in class t satisfies 2^t | (q - 1)
                    foreach my $dv (divisors($Mn >> $t, ($Hn - 1) >> $t)) {
                        my $q = ($dv << $t) + 1;
                        next if $q < $Tn;
                        last if $q > $Hn;
                        if (($q - $Tn) % $Ln == 0 && in_class_ui($q) && is_prime($q)) {
                            Rmpz_mul_ui($NN, $M2, $q);
                            push @results, Rmpz_init_set($NN);
                        }
                    }
                    next;
                }

                if ($native) {
                    my ($tn, $hn, $ln, $mn) = (Rmpz_get_ui($TT), Rmpz_get_ui($H), Rmpz_get_ui($L2), Rmpz_get_ui($M2M1),);
                    for (; $tn <= $hn ; $tn += $ln) {
                        if ($mn % ($tn - 1) == 0 && in_class_ui($tn) && is_prime($tn)) {
                            Rmpz_mul_ui($NN, $M2, $tn);
                            push @results, Rmpz_init_set($NN);
                        }
                    }
                    next;
                }

                while (Rmpz_cmp($TT, $H) <= 0) {
                    Rmpz_sub_ui($tmp1, $TT, 1);
                    if (Rmpz_divisible_p($M2M1, $tmp1) && in_class_mpz($TT) && mpz_is_prime($TT)) {
                        Rmpz_mul($NN, $M2, $TT);
                        push @results, Rmpz_init_set($NN);
                    }
                    Rmpz_add($TT, $TT, $L2);
                }
            }
        };

        $search->(0, 0, $k);
    }

    my $bits  = Rmpz_sizeinbase($B, 2);
    my $max_t = int(($bits - 1) / $k);

    my @active;
    my $global_sieve_max = 3;

    for my $t (0 .. $max_t) {
        my $pref = class_prefix($t, $k);
        next if !$pref;
        my $s = sieve_for($pref, $k);
        $global_sieve_max = $s if $s > $global_sieve_max;
        push @active, [$t, $pref];
    }

    extend_primes($global_sieve_max);

    for my $entry (@active) {
        search_class($entry->[0], $entry->[1]);
    }

    @results = sort { Rmpz_cmp($a, $b) } @results;

    if ($verbose) {
        printf STDERR "k=%d, base=%s, sieve=%d, classes=%d, nodes=%d, tails=%d, forced=%d, factorizations=%d, results=%d, time=%.3f s\n",
          $k, $base_str, $have_primes, scalar(@active), $visited_nodes, $tail_nodes, $forced_nodes, $factorizations, scalar(@results), time() - $started;
    }

    return \@results;
}

# ---------------------------------------------------------------------------
# Command-line interface and examples
# ---------------------------------------------------------------------------

sub usage () {
    print <<'USAGE';
Usage:
  perl carmichael_spsp_in_range.pl [options] A B k [base]

Generate all Carmichael numbers with exactly k distinct prime factors in the
inclusive interval [A, B] that are also strong Fermat pseudoprimes to base
(default base = 2).

Options:
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when <= N candidates remain (16)
  --force-ratio=X   Factor directly when candidates <= X * loop estimate (0.75)
  --step-div=N      Use divisors(m-1) when terminal progression >= N steps (64)
  --verbose         Print search statistics to STDERR
  --help            Show this help

With no positional arguments, runs default examples.
A negative or "+"-prefixed argument must follow "--".
USAGE
}

my $force_bits  = 64;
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
  or die "Try --help for usage.\n";

if ($help) {
    usage();
    exit 0;
}

my %opts = (
            force_bits  => $force_bits,
            force_count => $force_count,
            force_ratio => $force_ratio,
            step_div    => $step_div,
            verbose     => $verbose,
           );

if (!@ARGV) {
    my $arr = generate_carmichael_spsp(1, 1e8, 3, 2, %opts);
    say "k=3, base=2 in [1, 10^8] (", scalar(@$arr),                          " terms):";
    say '[',                          join(', ', map { z_string($_) } @$arr), ']';
}
else {
    die "Expected 3 or 4 positional arguments: A B k [base]\n"
      if @ARGV < 3 || @ARGV > 4;
    my ($A, $B, $k, $base) = @ARGV;
    $base //= 2;
    my $arr = generate_carmichael_spsp($A, $B, $k, $base, %opts);
    say '[', join(', ', map { z_string($_) } @$arr), ']';
}
