#!/usr/bin/env perl

# Generate the smallest Carmichael number (OEIS A002997) with n distinct prime
# factors that is also a strong pseudoprime to base 2 (OEIS A001262).
#
# Requires Math::Prime::Util >= 0.74 and Math::GMPz.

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

sub smallest_carmichael_spsp2 ($k, %opt) {

    die "n must be an integer >= 3\n"
      if !defined($k) || "$k" !~ /\A\d+\z/ || $k < 3;
    $k = 0 + $k;

    my $force_bits  = $opt{force_bits}  // 64;
    my $force_count = $opt{force_count} // 16;
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $step_div    = $opt{step_div}    // 64;
    my $verbose     = $opt{verbose}     // 0;

    my $started = time();

    my $TWO  = Rmpz_init_set_ui(2);
    my $NULL = $Math::GMPz::NULL;

    my $bound     = Rmpz_init();
    my $best      = Rmpz_init();
    my $have_best = 0;
    my $gen       = 0;

    # Packed prime tables per 2-adic order class t = v_2(ord_p(2)).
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
    my ($ord_m, $ord_l, $ord_q, $ord_inv, $ord_tmp, $ord_max_q) =
      map { Rmpz_init() } 1 .. 6;

    my sub record_best ($n) {
        Rmpz_set($best, $n);
        Rmpz_sub_ui($bound, $n, 1);
        $have_best = 1;
        ++$gen;
    }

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

    # Check whether odd prime p has v_2(ord_p(2)) == $cur_t.
    my sub in_class_ui ($p) {
        my $m8 = $p & 7;
        return ($cur_t == 1 ? 1 : 0) if $m8 == 3;
        return ($cur_t == 2 ? 1 : 0) if $m8 == 5;
        return ($cur_t == 0 ? 1 : 0) if $m8 == 7;

        # Here p == 1 (mod 8)
        my $v = valuation($p - 1, 2);
        if ($cur_t == 0) {
            return powmod(2, ($p - 1) >> $v, $p) == 1 ? 1 : 0;
        }
        return 0 if $v <= $cur_t;
        return powmod(2, ($p - 1) >> ($v - $cur_t + 1), $p) == $p - 1 ? 1 : 0;
    }

    my sub in_class_mpz ($z) {
        my $m8 = Rmpz_get_ui($z) & 7;
        return ($cur_t == 1 ? 1 : 0) if $m8 == 3;
        return ($cur_t == 2 ? 1 : 0) if $m8 == 5;
        return ($cur_t == 0 ? 1 : 0) if $m8 == 7;

        # Here z == 1 (mod 8)
        Rmpz_sub_ui($chk1, $z, 1);
        my $v = Rmpz_scan1($chk1, 0);
        if ($cur_t == 0) {
            Rmpz_fdiv_q_2exp($chk1, $chk1, $v);
            Rmpz_powm($chk2, $TWO, $chk1, $z);
            return Rmpz_cmp_ui($chk2, 1) == 0 ? 1 : 0;
        }
        return 0 if $v <= $cur_t;
        Rmpz_fdiv_q_2exp($chk1, $chk1, $v - $cur_t + 1);
        Rmpz_powm($chk2, $TWO, $chk1, $z);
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

            foreach my $p (@$list) {
                my $m8 = $p & 7;
                my $t;
                if ($m8 == 3) {
                    $t = 1;
                }
                elsif ($m8 == 5) {
                    $t = 2;
                }
                elsif ($m8 == 7) {
                    $t = 0;
                }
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

            foreach my $t (keys %new_p) {
                $class_primes[$t] .= $new_p{$t};
            }
        }

        $have_primes = $limit;
    }

    # Prefix products of the first c primes in class t (unconditional lower bound).
    my sub class_prefix ($t, $c) {
        my @prefix = (Rmpz_init_set_ui(1));
        my $idx    = 0;

        while (@prefix <= $c) {
            my $count = class_size($t);
            while ($idx < $count && @prefix <= $c) {
                my $p = prime_at($t, $idx++);
                my $z = Rmpz_init();
                Rmpz_mul_ui($z, $prefix[-1], $p);
                push @prefix, $z;
            }
            last if @prefix > $c;
            my $next = $have_primes < 16_384 ? 16_384 : $have_primes * 2;
            extend_primes($next);
        }

        return \@prefix;
    }

    # Largest non-terminal prime needed in class t given current $bound.
    my sub sieve_for ($prefix, $c) {
        my $limit = Rmpz_init_set_ui(3);

        for my $depth (0 .. $c - 2) {
            Rmpz_fdiv_q($tmp1, $bound, $prefix->[$depth]);
            Rmpz_root($tmp1, $tmp1, $c - $depth);
            Rmpz_set($limit, $tmp1) if Rmpz_cmp($tmp1, $limit) > 0;
        }

        die "Search bound exceeds native prime table capacity\n"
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

    # Priority & feasibility bound for selecting p = prime_at($t, $i) at depth d.
    my sub child_priority ($t, $m, $L, $i, $p, $left, $min_n, $min_n_matters, $sieve_max) {
        my $pm1 = $p - 1;
        return if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

        Rmpz_lcm_ui($ord_l, $L, $pm1);
        return if Rmpz_cmp($ord_l, $bound) >= 0;

        Rmpz_mul_ui($ord_m, $m, $p);

        Rmpz_set_ui($ord_q, 1);
        my $nclass   = class_size($t);
        my $sentinel = $sieve_max + 1;
        for my $j (1 .. $left) {
            my $q = ($i + $j < $nclass) ? prime_at($t, $i + $j) : $sentinel;
            Rmpz_mul_ui($ord_q, $ord_q, $q);
        }

        if ($min_n_matters) {
            Rmpz_cdiv_q($ord_tmp, $min_n, $ord_m);
            Rmpz_set($ord_q, $ord_tmp) if Rmpz_cmp($ord_tmp, $ord_q) > 0;
        }

        if (Rmpz_cmp_ui($ord_l, 1) > 0) {
            Rmpz_invert($ord_inv, $ord_m, $ord_l) or return;

            if (Rmpz_cmp($ord_inv, $ord_q) < 0) {
                Rmpz_sub($ord_tmp, $ord_q, $ord_inv);
                Rmpz_cdiv_q($ord_tmp, $ord_tmp, $ord_l);
                Rmpz_addmul($ord_inv, $ord_tmp, $ord_l);
            }
            Rmpz_set($ord_q, $ord_inv);
        }

        Rmpz_fdiv_q($ord_max_q, $bound, $ord_m);
        return if Rmpz_cmp($ord_q, $ord_max_q) > 0;

        Rmpz_mul($ord_tmp, $ord_m, $ord_q);
        return Rmpz_get_str($ord_tmp, 10);
    }

    my sub search_class ($t, $lower, $prefix) {
        return if Rmpz_cmp($prefix->[$k], $bound) > 0;

        $cur_t = $t;

        my $min_n         = Rmpz_init_set($lower);
        my $min_n_matters = 1;
        if (Rmpz_cmp($prefix->[$k], $min_n) >= 0) {
            Rmpz_set($min_n, $prefix->[$k]);
            $min_n_matters = 0;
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

        my $search = sub ($d, $i0, $rem) {
            my $m    = $M[$d];
            my $L    = $LL[$d];
            my $qmax = $QM[$d];
            my $qmin = $QN[$d];
            my $aq   = $AQ[$d];

            Rmpz_fdiv_q($qmax, $bound, $m);

            Rmpz_root($tmp1, $qmax, $rem);
            my $hi = Rmpz_get_ui($tmp1);
            $hi = $sieve_max if $hi > $sieve_max;

            my $hi_idx = upper_index($t, $hi);
            return if $hi_idx < $i0;

            my $lo       = prime_at($t, $i0);
            my $sentinel = $sieve_max + 1;

            Rmpz_set_ui($qmin, 1);
            for my $j (0 .. $rem - 1) {
                my $q = ($i0 + $j < $nclass) ? prime_at($t, $i0 + $j) : $sentinel;
                Rmpz_mul_ui($qmin, $qmin, $q);
            }
            return if Rmpz_cmp($qmin, $qmax) > 0;

            if ($min_n_matters) {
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
                        Rmpz_set($cand, $inv);
                        while (Rmpz_cmp($cand, $qmax) <= 0) {
                            Rmpz_mul($prod, $m, $cand);
                            last if Rmpz_cmp($prod, $bound) > 0;

                            my $qs = Rmpz_fits_ulong_p($cand) ? Rmpz_get_ui($cand) : Rmpz_get_str($cand, 10);
                            if (is_rough($qs, $lo) && is_almost_prime($rem, $qs)) {
                                my @f = factor_exp($qs);
                                if (@f == $rem && $f[0][0] >= $lo) {
                                    my $ok = 1;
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
                                    if ($ok) {
                                        record_best($prod);
                                        return;
                                    }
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
                my $width     = $hi_idx - $i0 + 1;

                if ($rem <= 4 && $width <= 64) {
                    my @choices;
                    for (my $i = $i0 ; $i <= $hi_idx ; ++$i) {
                        my $p   = prime_at($t, $i);
                        my $key = child_priority($t, $m, $L, $i, $p, $rem - 1, $min_n, $min_n_matters, $sieve_max);
                        push @choices, [$key, $i] if defined $key;
                    }

                    @choices = sort { length($a->[0]) <=> length($b->[0]) || $a->[0] cmp $b->[0] } @choices;

                    for my $choice (@choices) {
                        my $i = $choice->[1];
                        my $p = prime_at($t, $i);
                        next if $p > $hi;

                        my $pm1 = $p - 1;
                        next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;
                        Rmpz_lcm_ui($child_lcm, $L, $pm1);
                        next if Rmpz_cmp($child_lcm, $bound) >= 0;

                        Rmpz_mul_ui($child_m, $m, $p);

                        my $g = $gen;
                        __SUB__->($d + 1, $i + 1, $rem - 1);

                        if ($g != $gen) {
                            Rmpz_fdiv_q($qmax, $bound, $m);
                            Rmpz_root($tmp1, $qmax, $rem);
                            $hi     = Rmpz_get_ui($tmp1);
                            $hi     = $sieve_max if $hi > $sieve_max;
                            $hi_idx = upper_index($t, $hi);
                        }
                    }
                    return;
                }

                my $min_full = Rmpz_init();
                my $g        = $gen;

                for (my $i = $i0 ; $i <= $hi_idx ; ++$i) {
                    my $p = prime_at($t, $i);
                    last if $p > $hi;

                    my $pm1 = $p - 1;
                    next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

                    Rmpz_lcm_ui($child_lcm, $L, $pm1);
                    next if Rmpz_cmp($child_lcm, $bound) >= 0;

                    Rmpz_mul_ui($child_m, $m, $p);

                    # Monotonic lower-bound cutoff for remaining siblings
                    Rmpz_set($min_full, $child_m);
                    for my $j (1 .. $rem - 1) {
                        my $q = ($i + $j < $nclass) ? prime_at($t, $i + $j) : $sentinel;
                        Rmpz_mul_ui($min_full, $min_full, $q);
                    }
                    last if Rmpz_cmp($min_full, $bound) > 0;

                    __SUB__->($d + 1, $i + 1, $rem - 1);

                    if ($g != $gen) {
                        $g = $gen;
                        Rmpz_fdiv_q($qmax, $bound, $m);
                        Rmpz_root($tmp1, $qmax, $rem);
                        $hi     = Rmpz_get_ui($tmp1);
                        $hi     = $sieve_max if $hi > $sieve_max;
                        $hi_idx = upper_index($t, $hi);
                        last if Rmpz_cmp($min_full, $bound) > 0;
                    }
                }
                return;
            }

            # ---- Inlined tail: p = p_{k-1} and terminal prime q = p_k ----
            for (my $i = $i0 ; $i <= $hi_idx ; ++$i) {
                my $p = prime_at($t, $i);
                last if $p > $hi;

                my $pm1 = $p - 1;
                Rmpz_lcm_ui($L2, $L, $pm1);
                next if Rmpz_cmp($L2, $bound) >= 0;

                Rmpz_mul_ui($M2, $m, $p);

                # Rejects gcd(m, p - 1) != 1 and finds M2^(-1) mod L2 simultaneously
                Rmpz_invert($TT, $M2, $L2) or next;

                Rmpz_fdiv_q_ui($H, $qmax, $p);
                next if Rmpz_cmp($TT, $H) > 0;

                # Korselt proper-divisor bound: (p_k - 1) | (M2 - 1) => p_k <= (M2 + 1) / 2
                Rmpz_add_ui($tmp1, $M2, 1);
                Rmpz_fdiv_q_2exp($tmp1, $tmp1, 1);
                Rmpz_set($H, $tmp1) if Rmpz_cmp($tmp1, $H) < 0;
                next                if Rmpz_cmp($TT,   $H) > 0;

                my $next_class_p = ($i + 1 < $nclass) ? prime_at($t, $i + 1) : $sentinel;
                Rmpz_set_ui($LO, $next_class_p);
                if ($min_n_matters) {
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

                Rmpz_sub_ui($M2M1, $M2, 1);
                my $hit = 0;

                # Single candidate in progression
                Rmpz_add($tmp1, $TT, $L2);
                if (Rmpz_cmp($tmp1, $H) > 0) {
                    Rmpz_sub_ui($tmp1, $TT, 1);
                    if (Rmpz_divisible_p($M2M1, $tmp1) && in_class_mpz($TT) && mpz_is_prime($TT)) {
                        Rmpz_mul($NN, $M2, $TT);
                        $hit = 1;
                    }
                }
                else {
                    Rmpz_sub($tmp1, $H, $TT);
                    Rmpz_fdiv_q($tmp1, $tmp1, $L2);

                    my $native = Rmpz_fits_ulong_p($M2M1) && Rmpz_fits_ulong_p($H) && Rmpz_fits_ulong_p($L2);

                    if ($native && $step_div > 0 && Rmpz_fits_ulong_p($tmp1) && Rmpz_get_ui($tmp1) >= $step_div) {
                        my ($Hn, $Tn, $Ln) = (Rmpz_get_ui($H), Rmpz_get_ui($TT), Rmpz_get_ui($L2));
                        foreach my $dv (divisors(Rmpz_get_ui($M2M1), $Hn - 1)) {
                            my $q = $dv + 1;
                            next if $q < $Tn;
                            last if $q > $Hn;
                            if (($q - $Tn) % $Ln == 0 && in_class_ui($q) && is_prime($q)) {
                                Rmpz_mul_ui($NN, $M2, $q);
                                $hit = 1;
                                last;
                            }
                        }
                    }
                    elsif ($native) {
                        my ($tn, $hn, $ln, $mn) = (Rmpz_get_ui($TT), Rmpz_get_ui($H), Rmpz_get_ui($L2), Rmpz_get_ui($M2M1),);
                        for (; $tn <= $hn ; $tn += $ln) {
                            if ($mn % ($tn - 1) == 0 && in_class_ui($tn) && is_prime($tn)) {
                                Rmpz_mul_ui($NN, $M2, $tn);
                                $hit = 1;
                                last;
                            }
                        }
                    }
                    else {
                        while (Rmpz_cmp($TT, $H) <= 0) {
                            Rmpz_sub_ui($tmp1, $TT, 1);
                            if (Rmpz_divisible_p($M2M1, $tmp1) && in_class_mpz($TT) && mpz_is_prime($TT)) {
                                Rmpz_mul($NN, $M2, $TT);
                                $hit = 1;
                                last;
                            }
                            Rmpz_add($TT, $TT, $L2);
                        }
                    }
                }

                if ($hit) {
                    record_best($NN);
                    Rmpz_fdiv_q($qmax, $bound, $m);
                    Rmpz_root($tmp1, $qmax, 2);
                    $hi     = Rmpz_get_ui($tmp1);
                    $hi     = $sieve_max if $hi > $sieve_max;
                    $hi_idx = upper_index($t, $hi);
                }
            }
        };

        $search->(0, 0, $k);
    }

    # Compute initial lower bound from the minimum k-prime product across classes.
    my @global_prefix;
    $global_prefix[1] = class_prefix(1, $k);
    my $lower = Rmpz_init_set($global_prefix[1][$k]);

    my $max_init_t = int((Rmpz_sizeinbase($lower, 2) - 1) / $k);
    for my $t (0 .. $max_init_t) {
        $global_prefix[$t] //= class_prefix($t, $k);
        Rmpz_set($lower, $global_prefix[$t][$k])
          if Rmpz_cmp($global_prefix[$t][$k], $lower) < 0;
    }

    my $upper = Rmpz_init();
    Rmpz_mul_2exp($upper, $lower, 1);

    # Search doubling windows [lower, upper] until the minimal term is found.
    while (1) {
        Rmpz_set($bound, $upper);
        $have_best = 0;

        my $bits  = Rmpz_sizeinbase($bound, 2);
        my $max_t = int(($bits - 1) / $k);

        my @active;
        my $global_sieve_max = 3;

        for my $t (0 .. $max_t) {
            $global_prefix[$t] //= class_prefix($t, $k);
            next if Rmpz_cmp($global_prefix[$t][$k], $bound) > 0;
            my $s = sieve_for($global_prefix[$t], $k);
            $global_sieve_max = $s if $s > $global_sieve_max;
            push @active, [$s, $t];
        }

        extend_primes($global_sieve_max);

        # Search sparsest classes first so any discovered solution tightens $bound early.
        @active = sort { $a->[0] <=> $b->[0] } @active;
        for my $entry (@active) {
            my $t = $entry->[1];
            search_class($t, $lower, $global_prefix[$t]);
        }

        if ($have_best) {
            if ($verbose) {
                printf STDERR "n=%d, result=%s, sieve_max=%d, time=%.3f s\n", $k, Rmpz_get_str($best, 10), $have_primes, time() - $started;
            }
            return Rmpz_get_str($best, 10);
        }

        Rmpz_add_ui($lower, $upper, 1);
        Rmpz_mul_2exp($upper, $upper, 1);
    }
}

# ---------------------------------------------------------------------------
# Command-line interface
# ---------------------------------------------------------------------------

my $force_bits  = 64;
my $force_count = 16;
my $force_ratio = 0.75;
my $step_div    = 64;
my $verbose     = 0;
my $help        = 0;

GetOptions(
           'force-bits=i'  => \$force_bits,
           'force-count=i' => \$force_count,
           'force-ratio=f' => \$force_ratio,
           'step-div=i'    => \$step_div,
           'verbose!'      => \$verbose,
           'help|h'        => \$help,
          )
  or die "Try --help for usage.\n";

if ($help) {
    print <<'USAGE';
Usage:
  perl carmichael_spsp2_smallest.pl [options] [n]

Compute the smallest Carmichael number with n distinct prime factors that is
also a strong pseudoprime to base 2. If n is omitted, computes n = 3..13.

Options:
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when <= N candidates remain (16)
  --force-ratio=X   Factor directly when candidates <= X * loop estimate (0.75)
  --step-div=N      Use divisors(m-1) when terminal progression >= N steps (64)
  --verbose         Print timing and sieve statistics to STDERR
  --help            Show this help
USAGE
    exit 0;
}

my %opts = (
            force_bits  => $force_bits,
            force_count => $force_count,
            force_ratio => $force_ratio,
            step_div    => $step_div,
            verbose     => $verbose,
           );

if (@ARGV) {
    die "Expected a single integer argument n >= 3\n" if @ARGV != 1;
    say smallest_carmichael_spsp2($ARGV[0], %opts);
}
else {
    for my $n (3 .. 13) {
        say "a($n) = ", smallest_carmichael_spsp2($n, %opts);
    }
}
