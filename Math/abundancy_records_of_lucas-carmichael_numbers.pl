#!/usr/bin/env perl

# Daniel "Trizen" Șuteu
# https://github.com/trizen

# Lucas-Carmichael numbers (OEIS A006972) that have an abundancy index sigma(n)/n larger
# than the abundancy index of all the smaller Lucas-Carmichael numbers:
#
#   399, 6304359999, 408598269695, 517270926095, 20203946790335, ...
#
# Usage:
#   perl abundant_lucas_carmichael_numbers.pl [options]
#
# Options:
#   --ratio=T         The abundancy threshold: find the least Lucas-Carmichael number with
#                     sigma(n)/n > T.  T is an integer, a decimal number or a fraction a/b
#                     (default: 2)
#   --min=N           Only numbers >= N are searched (default: 1)
#   --max=N           Inclusive upper bound of the search (default: unbounded doubling)
#   --records         Print the abundancy records up to --max (default: 2^58)
#   --force-bits=N    Factor cofactors only when they have at most N bits (default: 128)
#   --force-count=N   Always factor directly when at most N candidates remain (default: 16)
#   --force-ratio=X   Also factor directly whenever the number of candidates is at most
#                     X * (estimated number of children) (default: 0.75; 0 = only --force-count)
#   --step-div=N      Use the divisors of (m-1) for the last prime when its progression has at
#                     least N steps (default: 64; 0 disables)
#   --table-max=N     Maximum prime cached in the packed binary table (default: 100000000)
#   --verbose         Print statistics to STDERR
#   --help            Show this help
#
# Requires Math::GMPz, Math::Prime::Util >= 0.74 and Math::Prime::Util::GMP.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz             qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);
use Math::Prime::Util::GMP ();

use constant LOG2 => log(2);

# ---------------------------------------------------------------------------
# Solver factory: returns  find($Tn, $Td, $A, $Bmax)  that finds the smallest
# Lucas-Carmichael number n in [A, Bmax] with sigma(n)/n > Tn/Td (undef if none).
# ---------------------------------------------------------------------------

sub make_abundant_lucas_carmichael_solver (%opt) {

    my $force_bits  = $opt{force_bits}  // 128;
    my $force_count = $opt{force_count} // 16;
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $step_div    = $opt{step_div}    // 64;
    my $table_max   = $opt{table_max}   // 100_000_000;
    my $verbose     = $opt{verbose}     // 0;

    die "force_bits must be a non-negative integer\n"  if $force_bits  !~ /\A\d+\z/;
    die "force_count must be a non-negative integer\n" if $force_count !~ /\A\d+\z/;
    die "force_ratio must be a non-negative number\n"  if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;
    die "step_div must be a non-negative integer\n"    if $step_div    !~ /\A\d+\z/;
    die "table_max must be an integer >= 100000\n"     if $table_max   !~ /\A\d+\z/ || $table_max < 100_000;

    ($force_bits, $force_count, $step_div, $table_max) =
      map { 0 + $_ } ($force_bits, $force_count, $step_div, $table_max);

    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    # ---- state ----------------------------------------------------------------

    my $NULL = $Math::GMPz::NULL;

    my $B         = Rmpz_init();    # current inclusive upper bound; lowered on every find
    my $logB      = 0.0;            # natural logarithm of B
    my $best      = Rmpz_init();
    my $best_sig  = Rmpz_init();
    my $have_best = 0;

    # threshold  sigma(n)/n > Tn/Td
    my ($TN, $TD) = (Rmpz_init(), Rmpz_init());
    my $logT = 0.0;

    # Compact packed binary prime buffer: 4 bytes/prime ('L<') below 2^32,
    # upgraded on demand to 8 bytes/prime ('Q<') above 2^32.
    my $prime_buf    = '';
    my $prime_count  = 0;
    my $have_primes  = 2;
    my $record_bytes = 4;
    my $pack_fmt     = 'L<';
    my $unpack_fmt   = 'L<';
    my $prime_chunk  = 1_000_000;

    # Decoupled abundancy log tables (extended lazily ONLY while sigma(m)/m <= T):
    #   tab 0: all odd primes                               (gcd(m, 15) == 1)
    #   tab 1: odd primes p != 2 (mod 3)                    (3 | m, 5 !| m)
    #   tab 2: odd primes p != 4 (mod 5)                    (5 | m, 3 !| m)
    #   tab 3: odd primes p != 2 (mod 3) and p != 4 (mod 5) (15 | m)
    my (@LP, @LA);
    my @FCUMP        = ([0.0], [0.0], [0.0], [0.0]);
    my @FCUMAB       = ([0.0], [0.0], [0.0], [0.0]);
    my @FIDX         = ([], [], [], []);
    my $log_have_idx = 0;    # number of prime indices populated in @LP/@LA/@FCUMP/@FCUMAB/@FIDX

    my ($visited, $dead_children, $unique_children, $forced_nodes, $factorizations, $walks, $walk_steps, $divisor_runs) = (0) x 8;

    # Scratch values (never live across a recursive call)
    my ($T, $T2, $T3, $F, $FBASE, $Q, $N1, $N, $SGN) = map { Rmpz_init() } 1 .. 9;
    my ($L2, $M2, $F2, $Q2, $LO, $QM, $AQ, $SQ) = map { Rmpz_init() } 1 .. 8;

    my @M  = map { Rmpz_init() } 0 .. 100;    # m at every depth
    my @SG = map { Rmpz_init() } 0 .. 100;    # sigma(m)
    my @LL = map { Rmpz_init() } 0 .. 100;    # lcm(p + 1)

    # ---- helpers --------------------------------------------------------------

    my sub mpz_log ($z) {
        my ($d, $exp) = Rmpz_get_d_2exp($z);
        return $d > 0 ? log($d) + $exp * LOG2 : 0.0;
    }

    my sub set_bound ($z) {
        Rmpz_set($B, $z);
        $logB = mpz_log($B);
    }

    my sub record ($n, $sig) {
        Rmpz_set($best,     $n);
        Rmpz_set($best_sig, $sig);
        $have_best = 1;
        Rmpz_sub_ui($T, $n, 1);    # strictly smaller numbers only from now on
        set_bound($T);
    }

    my sub z_is_prime ($z) {
        return Rmpz_fits_ulong_p($z)
          ? is_prime(Rmpz_get_ui($z))
          : Math::Prime::Util::GMP::is_prime(Rmpz_get_str($z, 10));
    }

    # sigma(n)/n > T  <=>  sigma(n) * Td > Tn * n
    my sub above_threshold ($n, $sig) {
        Rmpz_mul($T2, $sig, $TD);
        Rmpz_mul($T3, $n,   $TN);
        return Rmpz_cmp($T2, $T3) > 0;
    }

    my sub upgrade_prime_table {
        return if $record_bytes == 8;

        my $new_buf = '';
        for (my $off = 0 ; $off < $prime_count ; $off += 100_000) {
            my $take = $prime_count - $off;
            $take = 100_000 if $take > 100_000;
            my @p = unpack('L<*', substr($prime_buf, $off * 4, $take * 4));
            $new_buf .= pack('Q<*', @p);
        }

        $prime_buf    = $new_buf;
        $record_bytes = 8;
        $pack_fmt     = 'Q<';
        $unpack_fmt   = 'Q<';
    }

    my sub prime_at ($i) {
        return unpack($unpack_fmt, substr($prime_buf, $i * $record_bytes, $record_bytes));
    }

    # Extend packed binary prime buffer up to $limit in fixed chunks
    my sub extend_primes ($limit) {
        return if $limit <= $have_primes;

        for (my $lo = $have_primes + 1 ; $lo <= $limit ; $lo += $prime_chunk) {
            my $hi = $lo + $prime_chunk - 1;
            $hi = $limit if $hi > $limit;
            upgrade_prime_table() if $hi > 0xffffffff && $record_bytes == 4;

            my $list = primes($lo, $hi);
            $prime_buf .= pack($pack_fmt . '*', @$list);
            $prime_count += scalar(@$list);
        }

        $have_primes = $limit;
    }

    # Ensure packed table covers index $i (up to $table_max)
    my sub ensure_prime_index ($i) {
        while ($i >= $prime_count && $have_primes < $table_max) {
            my $next = $have_primes < 1024 ? 2048 : 2 * $have_primes;
            $next = $table_max if $next > $table_max;
            extend_primes($next);
        }
    }

    # Lazily extend abundancy log tables up to prime index $target_idx (inclusive)
    my sub extend_log_tables ($target_idx) {
        return if $target_idx < $log_have_idx;

        ensure_prime_index($target_idx);
        my $end = $target_idx < $prime_count ? $target_idx : ($prime_count - 1);
        return if $end < $log_have_idx;

        my ($c0, $c1, $c2, $c3) = @FCUMP;
        my ($a0, $a1, $a2, $a3) = @FCUMAB;
        my ($x0, $x1, $x2, $x3) = @FIDX;

        # Unpack slice in bulk to avoid repeated substr/unpack overhead
        my $take  = $end - $log_have_idx + 1;
        my @slice = unpack($unpack_fmt . '*', substr($prime_buf, $log_have_idx * $record_bytes, $take * $record_bytes));

        foreach my $p (@slice) {
            my ($lp, $la) = (log($p), log(1 + 1 / $p));
            push @LP, $lp;
            push @LA, $la;

            push @$x0, scalar(@$c0) - 1;
            push @$c0, $c0->[-1] + $lp;
            push @$a0, $a0->[-1] + $la;

            my $ok3 = ($p % 3 != 2);
            my $ok5 = ($p % 5 != 4);

            push @$x1, scalar(@$c1) - 1;
            if ($ok3) {
                push @$c1, $c1->[-1] + $lp;
                push @$a1, $a1->[-1] + $la;
            }

            push @$x2, scalar(@$c2) - 1;
            if ($ok5) {
                push @$c2, $c2->[-1] + $lp;
                push @$a2, $a2->[-1] + $la;
            }

            push @$x3, scalar(@$c3) - 1;
            if ($ok3 && $ok5) {
                push @$c3, $c3->[-1] + $lp;
                push @$a3, $a3->[-1] + $la;
            }
        }

        $log_have_idx = $end + 1;
    }

    # Ensure filtered table $tab has enough primes past $j0 to exceed $budget
    my sub ensure_budget ($tab, $j0, $budget) {
        my $cump = $FCUMP[$tab];
        while ($#$cump <= $j0 || $cump->[-1] - $cump->[$j0] <= $budget + 1e-12) {
            my $prev = $log_have_idx;
            extend_log_tables($log_have_idx < 512 ? 1024 : 2 * $log_have_idx - 1);
            last if $log_have_idx == $prev;
        }
    }

    # Minimum number of primes >= prime_at($i0) (in filtered table $tab) needed so that
    # current log(sigma(m)/m) = $la exceeds $logT. Returns ($r_min, $possible).
    my sub min_primes_needed ($tab, $i0, $la, $bud_total, $floor_r) {
        my $need = $logT - $la - 1e-12;
        return ($floor_r, 1) if $need <= 0.0;

        extend_log_tables($i0);
        return ($floor_r, 1) if $i0 >= $log_have_idx;

        my $j0    = $FIDX[$tab][$i0];
        my $cump  = $FCUMP[$tab];
        my $cumab = $FCUMAB[$tab];

        while ($#$cumab <= $j0 + $floor_r || $cumab->[-1] - $cumab->[$j0] <= $need) {

            # Stop immediately if primes already exceed the logarithmic budget log(B/m)
            return ($floor_r, 0) if $#$cump > $j0 + $floor_r && $cump->[-1] - $cump->[$j0] > $bud_total + 1e-12;

            my $prev = $log_have_idx;
            extend_log_tables($log_have_idx < 512 ? 1024 : 2 * $log_have_idx - 1);
            return ($floor_r, 1) if $log_have_idx == $prev;
        }

        # Binary search for smallest r >= $floor_r with cumab[j0 + r] - cumab[j0] > need
        my ($lo, $hi) = ($floor_r, $#$cumab - $j0);
        my $base_a = $cumab->[$j0];
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            if   ($cumab->[$j0 + $mid] - $base_a > $need) { $hi = $mid }
            else                                          { $lo = $mid + 1 }
        }

        return ($lo, 0) if $cump->[$j0 + $lo] - $cump->[$j0] > $bud_total + 1e-12;
        return ($lo, 1);
    }

    # Test whether candidate cofactor Q (with all prime factors >= $p_min and at least
    # $min_factors prime factors) yields a valid Lucas-Carmichael number n = m * Q with sigma(n)/n > T.
    # Sets $N and $SGN on success.
    my sub test_cofactor ($m_cur, $sig_cur, $Q_cand, $p_min, $min_factors) {
        ++$factorizations;

        if (Rmpz_fits_ulong_p($Q_cand)) {
            my $q_ui = Rmpz_get_ui($Q_cand);
            return 0 if !is_rough($q_ui, $p_min);

            # If Q < p_min^2, Q cannot be composite -> Q must be prime and (Q + 1) | (m - 1)
            if ($p_min <= 4294967295 && $q_ui < $p_min * $p_min) {
                return 0 if $min_factors > 1;
                Rmpz_sub_ui($N1, $m_cur, 1);
                return 0 if !Rmpz_divisible_ui_p($N1, $q_ui + 1);
                return 0 if !is_prime($q_ui);
                Rmpz_mul_ui($N,   $m_cur,   $q_ui);
                Rmpz_mul_ui($SGN, $sig_cur, $q_ui + 1);
                return above_threshold($N, $SGN);
            }

            my @f = factor_exp($q_ui);
            return 0 if @f < $min_factors;

            Rmpz_mul_ui($N, $m_cur, $q_ui);
            Rmpz_add_ui($N1, $N, 1);
            Rmpz_set($SGN, $sig_cur);

            for my $pe (@f) {
                my ($s, $e) = @$pe;
                return 0 if $e != 1;
                return 0 if !Rmpz_divisible_ui_p($N1, $s + 1);
                Rmpz_mul_ui($SGN, $SGN, $s + 1);
            }

            return above_threshold($N, $SGN);
        }

        my $qs = Rmpz_get_str($Q_cand, 10);
        return 0 if !is_rough($qs, $p_min);

        my @f = Math::Prime::Util::GMP::factor_exp($qs);
        return 0 if @f < $min_factors;

        Rmpz_mul($N, $m_cur, $Q_cand);
        Rmpz_add_ui($N1, $N, 1);
        Rmpz_set($SGN, $sig_cur);

        for my $pe (@f) {
            my ($s, $e) = @$pe;
            return 0 if $e != 1;
            if ($s < ~0) {
                return 0 if !Rmpz_divisible_ui_p($N1, $s + 1);
                Rmpz_mul_ui($SGN, $SGN, $s + 1);
            }
            else {
                Rmpz_set_str($T3, "$s", 10);
                Rmpz_add_ui($T3, $T3, 1);
                return 0 if !Rmpz_divisible_p($N1, $T3);
                Rmpz_mul($SGN, $SGN, $T3);
            }
        }

        return above_threshold($N, $SGN);
    }

    # ---- search of numbers n = m * Q (Q = 1 or product of larger primes) -------

    my sub search_root ($A_in) {

        my $A = Rmpz_init_set($A_in);

        Rmpz_set_ui($M[0],  1);
        Rmpz_set_ui($SG[0], 1);
        Rmpz_set_ui($LL[0], 1);

        # Search node: m = $M[$d], sigma(m) = $SG[$d], L = $LL[$d]; next primes >= $lo.
        # If $i0 >= 0, $lo = prime_at($i0); if $i0 < 0, $lo = $p_min (beyond cached table).
        # $tab is the filtered prime table index (0..3) determined by gcd(m, 15).
        my $search;
        $search = sub ($d, $p_min, $i0, $lm, $la, $tab) {

            ++$visited;

            my $m   = $M[$d];
            my $sig = $SG[$d];
            my $L   = $LL[$d];

            # ---- n = m itself ------------------------------------------------
            if ($d >= 3 && Rmpz_cmp($m, $A) >= 0) {
                Rmpz_add_ui($T, $m, 1);
                if (Rmpz_divisible_p($T, $L) && above_threshold($m, $sig)) {
                    record($m, $sig);
                }
            }

            if ($i0 >= 0) {
                ensure_prime_index($i0 + 2);
                $i0 = -1 if $i0 >= $prime_count;
            }
            my $lo = ($i0 >= 0) ? prime_at($i0) : $p_min;

            Rmpz_fdiv_q($QM, $B, $m);
            return if Rmpz_cmp_ui($QM, $lo) < 0;

            # Minimum number of remaining primes needed to exceed threshold T
            my $floor_r = ($d >= 2) ? 1 : (3 - $d);
            my ($r_min, $possible) =
              ($i0 >= 0)
              ? min_primes_needed($tab, $i0, $la, $logB - $lm, $floor_r)
              : ($floor_r, 1);
            return if !$possible;

            # Any completion with >= r_min primes has smallest prime <= floor((B/m)^(1/r_min))
            my $hic;
            if ($r_min <= 2) {
                Rmpz_sqrt($SQ, $QM);
                $hic = Rmpz_fits_ulong_p($SQ) ? Rmpz_get_ui($SQ) : ~0;
            }
            else {
                Rmpz_root($SQ, $QM, $r_min);
                $hic = Rmpz_fits_ulong_p($SQ) ? Rmpz_get_ui($SQ) : ~0;
                return if $hic < $lo;
            }

            Rmpz_cdiv_q($AQ, $A, $m);    # Q >= ceil(A / m)

            my $has_fbase = 0;
            if (Rmpz_cmp_ui($L, 1) > 0) {
                Rmpz_invert($FBASE, $m, $L) or return;
                Rmpz_sub($FBASE, $L, $FBASE);
                $has_fbase = 1;
            }

            # ---- forced completion -------------------------------------------
            # Every completion is n = m*Q with m*Q == -1 (mod L): Q = F + t*L.
            if ($has_fbase) {

                Rmpz_set($F, $FBASE);

                # Q >= max(lo, ceil(A/m))
                Rmpz_set_ui($LO, $lo);
                Rmpz_set($LO, $AQ) if Rmpz_cmp($AQ, $LO) > 0;

                if (Rmpz_cmp($F, $LO) < 0) {
                    Rmpz_sub($T, $LO, $F);
                    Rmpz_cdiv_q($T, $T, $L);
                    Rmpz_addmul($F, $T, $L);
                }

                return if Rmpz_cmp($F, $QM) > 0;    # no candidate at all

                if ($force_ok && Rmpz_sizeinbase($QM, 2) <= $force_bits) {

                    Rmpz_sub($T, $QM, $F);
                    Rmpz_fdiv_q($T, $T, $L);

                    if (Rmpz_fits_ulong_p($T)) {

                        my $cnt = Rmpz_get_ui($T) + 1;

                        my $thr = $force_count;
                        if ($force_ratio > 0 && $hic > $lo) {
                            my $by_cost = $force_ratio * ($hic / log($hic) - $lo / log($lo > 2 ? $lo : 3));
                            $thr = $by_cost if $by_cost > $thr;
                        }

                        if ($cnt <= $thr) {

                            ++$forced_nodes;
                            Rmpz_set($Q, $F);
                            my $min_f = ($d >= 2) ? 1 : (3 - $d);

                            while (Rmpz_cmp($Q, $QM) <= 0) {
                                if (test_cofactor($m, $sig, $Q, $lo, $min_f)) {
                                    record($N, $SGN);
                                    return;    # candidates are strictly increasing
                                }
                                Rmpz_add($Q, $Q, $L);
                            }

                            return;
                        }
                    }
                }
            }

            # ---- children: primes p <= hic -------------------------------------------
            if ($d + 1 >= scalar(@M)) {
                push @M,  Rmpz_init();
                push @SG, Rmpz_init();
                push @LL, Rmpz_init();
            }

            my $child_m   = $M[$d + 1];
            my $child_sig = $SG[$d + 1];
            my $child_lcm = $LL[$d + 1];

            # Right-advancing sliding-window pointer state for child abundancy pruning
            my @j_end = (-1, -1, -1, -1);

            # Evaluate a single candidate prime p (with next two primes p_next1, p_next2
            # and child table index child_i0, or -1 if beyond cached table).
            # Returns 0 if monotone abundancy bound terminates the loop, 1 otherwise.
            my $visit_prime = sub ($p, $lp, $la_p, $p_next1, $p_next2, $child_i0, $idx_for_viability) {

                my $bud = $logB - $lm - $lp;
                return 0 if $bud < -1e-12;

                # Cheapest filter first: p + 1 must be coprime to m
                return 1 if Rmpz_gcd_ui($NULL, $m, $p + 1) != 1;

                # Filtered table for child m' = m * p
                my $ctab = $tab;
                $ctab |= 1 if $p == 3;
                $ctab |= 2 if $p == 5;

                # Monotone abundancy check with O(1) amortized sliding window
                my $la2 = $la + $la_p;
                if ($la2 <= $logT + 1e-12 && $idx_for_viability >= 0) {
                    extend_log_tables($idx_for_viability + 1);
                    if ($idx_for_viability + 1 < $log_have_idx) {
                        my $j0   = $FIDX[$ctab][$idx_for_viability + 1];
                        my $cump = $FCUMP[$ctab];
                        my $base = $cump->[$j0];

                        ensure_budget($ctab, $j0, $bud);

                        my $je = $j_end[$ctab];
                        if ($je < $j0) {
                            my ($lo_b, $hi_b) = ($j0, $#$cump);
                            while ($lo_b < $hi_b) {
                                my $mid = ($lo_b + $hi_b + 1) >> 1;
                                if   ($cump->[$mid] - $base <= $bud + 1e-12) { $lo_b = $mid }
                                else                                         { $hi_b = $mid - 1 }
                            }
                            $je = $lo_b;
                        }
                        else {
                            $je = $#$cump if $je > $#$cump;
                            while ($je < $#$cump && $cump->[$je + 1] - $base <= $bud + 1e-12) {
                                ++$je;
                            }
                            while ($je > $j0 && $cump->[$je] - $base > $bud + 1e-12) {
                                --$je;
                            }
                        }
                        $j_end[$ctab] = $je;

                        my $gain = $FCUMAB[$ctab][$je] - $FCUMAB[$ctab][$j0];
                        if ($la2 + $gain <= $logT - 1e-12) {
                            return ($ctab == $tab) ? 0 : 1;
                        }
                    }
                }

                Rmpz_lcm_ui($L2, $L, $p + 1);

                # L divides n + 1, hence L <= n + 1 <= B + 1 (i.e. L - 1 <= n <= B)
                Rmpz_sub_ui($T, $L2, 1);
                return 1 if Rmpz_cmp($T, $B) > 0;

                Rmpz_mul_ui($M2, $m, $p);

                # Completions Q' satisfy Q' == -M2^(-1) (mod L2), Q' = 1 or Q' > p
                Rmpz_invert($F2, $M2, $L2) or return 1;
                Rmpz_sub($F2, $L2, $F2);

                if (Rmpz_cmp_ui($F2, 1) == 0) {

                    # Check Q' = 1 (n = M2 itself) directly
                    if ($d + 1 >= 3 && Rmpz_cmp($M2, $A) >= 0) {
                        Rmpz_mul_ui($T, $sig, $p + 1);
                        if (above_threshold($M2, $T)) {
                            record($M2, $T);
                            return 1;    # B is now M2 - 1, so no Q' > 1 can fit
                        }
                    }
                }

                # Lower bound LO for Q' > 1: at least p_next1 (or p_next1 * p_next2 at d=0) and ceil(A/M2)
                if ($d == 0) {
                    Rmpz_set_ui($LO, $p_next1);
                    Rmpz_mul_ui($LO, $LO, $p_next2);
                }
                else {
                    Rmpz_set_ui($LO, $p_next1);
                }
                Rmpz_cdiv_q($T, $A, $M2);
                Rmpz_set($LO, $T) if Rmpz_cmp($T, $LO) > 0;

                if (Rmpz_cmp($F2, $LO) < 0) {
                    Rmpz_sub($T, $LO, $F2);
                    Rmpz_cdiv_q($T, $T, $L2);
                    Rmpz_addmul($F2, $T, $L2);
                }

                Rmpz_fdiv_q($Q2, $B, $M2);

                if (Rmpz_cmp($F2, $Q2) > 0) {
                    ++$dead_children;
                    return 1;
                }

                # If F2 + L2 > Q2, F2 is the UNIQUE candidate Q' in the entire child subtree
                Rmpz_sub($T, $Q2, $F2);
                if (Rmpz_cmp($T, $L2) < 0 && $force_ok && Rmpz_sizeinbase($F2, 2) <= $force_bits) {
                    ++$unique_children;
                    Rmpz_mul_ui($T3, $sig, $p + 1);
                    my $min_f = ($d + 1 >= 3) ? 1 : (3 - ($d + 1));
                    if (test_cofactor($M2, $T3, $F2, $p_next1, $min_f)) {
                        record($N, $SGN);
                    }
                    return 1;
                }

                Rmpz_set($child_lcm, $L2);
                Rmpz_set($child_m,   $M2);
                Rmpz_mul_ui($child_sig, $sig, $p + 1);

                $search->($d + 1, $p_next1, $child_i0, $lm + $lp, $la2, $ctab);
                return 1;
            };

            my $done_children = 0;
            my $stream_from   = $lo;

            # 1) Iterate packed in-memory prime table first
            if ($i0 >= 0) {
                for (my $i = $i0 ; ; ++$i) {
                    ensure_prime_index($i + 2);
                    last if $i >= $prime_count;

                    my $p = prime_at($i);
                    if ($p > $hic) {
                        $done_children = 1;
                        last;
                    }

                    my ($p_next1, $p_next2, $child_i0);
                    if ($i + 2 < $prime_count) {
                        $p_next1  = prime_at($i + 1);
                        $p_next2  = prime_at($i + 2);
                        $child_i0 = $i + 1;
                    }
                    elsif ($i + 1 < $prime_count) {
                        $p_next1  = prime_at($i + 1);
                        $p_next2  = next_prime($p_next1);
                        $child_i0 = $i + 1;
                    }
                    else {
                        $p_next1  = next_prime($p);
                        $p_next2  = next_prime($p_next1);
                        $child_i0 = -1;
                    }

                    my ($lp, $la_p) =
                        ($i < $log_have_idx)
                      ? ($LP[$i], $LA[$i])
                      : (log($p), log(1 + 1 / $p));

                    if (!$visit_prime->($p, $lp, $la_p, $p_next1, $p_next2, $child_i0, $i)) {
                        $done_children = 1;
                        last;
                    }
                }

                $stream_from = $have_primes + 1 if !$done_children;
            }

            # 2) Stream primes beyond $table_max in fixed chunks without growing RAM
            if (!$done_children && $stream_from <= $hic) {
                for (my $clo = $stream_from ; $clo <= $hic ; $clo += $prime_chunk) {
                    my $chi = $clo + $prime_chunk - 1;
                    $chi = $hic if $chi > $hic;

                    my $list = primes($clo, $chi);
                    my $last = $#$list;

                    for (my $k = 0 ; $k <= $last ; ++$k) {
                        my $p = $list->[$k];
                        last if $p > $hic;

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

            # ---- single primes q > hic: (q+1) | (m-1), q == -m^(-1) (mod L), q < abundancy bound ----
            # Possible only when r_min == 1 (so a single prime can still reach threshold T).
            if ($has_fbase && $d >= 2 && $r_min == 1) {

                Rmpz_set($F, $FBASE);

                # q > hic, q >= lo, q >= ceil(A/m)
                Rmpz_set_ui($LO, $hic + 1);
                Rmpz_set_ui($T,  $lo);
                Rmpz_set($LO, $T)  if Rmpz_cmp($T,  $LO) > 0;
                Rmpz_set($LO, $AQ) if Rmpz_cmp($AQ, $LO) > 0;

                if (Rmpz_cmp($F, $LO) < 0) {
                    Rmpz_sub($T, $LO, $F);
                    Rmpz_cdiv_q($T, $T, $L);
                    Rmpz_addmul($F, $T, $L);
                }

                Rmpz_fdiv_q($Q2, $B, $m);    # B may have been lowered

                # (q + 1) divides even m - 1:  q <= m - 2
                Rmpz_sub_ui($T, $m, 2);
                Rmpz_set($Q2, $T) if Rmpz_cmp($T, $Q2) < 0;

                # If m is below threshold: sigma(m)*(q+1)*Td > Tn*m*q  <=>  q < sigma*Td / (Tn*m - sigma*Td)
                Rmpz_mul($T,  $sig, $TD);
                Rmpz_mul($T2, $m,   $TN);
                if (Rmpz_cmp($T2, $T) > 0) {
                    Rmpz_sub($T2, $T2, $T);
                    Rmpz_sub_ui($T, $T, 1);
                    Rmpz_fdiv_q($T, $T, $T2);    # q <= floor((sigma*Td - 1) / (Tn*m - sigma*Td))
                    Rmpz_set($Q2, $T) if Rmpz_cmp($T, $Q2) < 0;
                }

                return if Rmpz_cmp($F, $Q2) > 0;

                ++$walks;

                Rmpz_sub_ui($N1, $m, 1);    # m - 1

                Rmpz_sub($T, $Q2, $F);
                Rmpz_fdiv_q($T, $T, $L);    # number of steps - 1

                # Many steps: iterate over divisors d = q + 1 of m - 1 instead
                if ($step_div > 0 && Rmpz_fits_ulong_p($T) && Rmpz_get_ui($T) >= $step_div) {

                    ++$divisor_runs;

                    Rmpz_add_ui($T, $Q2, 1);    # d <= Q2 + 1
                    my $q2_fits = Rmpz_fits_ulong_p($T) && Rmpz_fits_ulong_p($L);

                    if ($q2_fits) {
                        my $dlimit = Rmpz_get_ui($T);
                        my $f_ui   = Rmpz_get_ui($F);
                        my $l_ui   = Rmpz_get_ui($L);
                        my $f_dv   = $f_ui + 1;
                        my $dvalue = Rmpz_fits_ulong_p($N1) ? Rmpz_get_ui($N1) : Rmpz_get_str($N1, 10);

                        foreach my $dv (divisors($dvalue, $dlimit)) {
                            next if $dv < $f_dv;
                            next if $dv & 1;
                            next if ($dv - $f_dv) % $l_ui != 0;
                            my $qn = $dv - 1;
                            next if !is_prime($qn);
                            Rmpz_mul_ui($N,   $m,   $qn);
                            Rmpz_mul_ui($SGN, $sig, $qn + 1);
                            if (above_threshold($N, $SGN)) {
                                record($N, $SGN);
                                last;
                            }
                        }
                    }
                    else {
                        my $dlimit = Rmpz_get_str($T, 10);
                        my $dvalue = Rmpz_fits_ulong_p($N1) ? Rmpz_get_ui($N1) : Rmpz_get_str($N1, 10);

                        foreach my $dv (divisors($dvalue, $dlimit)) {
                            if ($dv <= ~0) {
                                Rmpz_set_ui($Q, $dv - 1);
                            }
                            else {
                                Rmpz_set_str($Q, "$dv", 10);
                                Rmpz_sub_ui($Q, $Q, 1);
                            }
                            next if Rmpz_cmp($Q, $F) < 0;
                            last if Rmpz_cmp($Q, $Q2) > 0;
                            Rmpz_sub($T, $Q, $F);
                            next if !Rmpz_divisible_p($T, $L);
                            next if !z_is_prime($Q);
                            Rmpz_mul($N, $m, $Q);
                            Rmpz_add_ui($T3, $Q, 1);
                            Rmpz_mul($SGN, $sig, $T3);

                            if (above_threshold($N, $SGN)) {
                                record($N, $SGN);
                                last;
                            }
                        }
                    }
                }

                # Few steps: walk arithmetic progression in native 64-bit integers when Q2, L fit
                elsif (Rmpz_fits_ulong_p($Q2) && Rmpz_fits_ulong_p($L)) {
                    my ($qn, $hn, $ln) = (Rmpz_get_ui($F), Rmpz_get_ui($Q2), Rmpz_get_ui($L));
                    if (Rmpz_fits_ulong_p($N1)) {
                        my $mn = Rmpz_get_ui($N1);
                        for (; $qn <= $hn ; $qn += $ln) {
                            ++$walk_steps;
                            if ($mn % ($qn + 1) == 0 && is_prime($qn)) {
                                Rmpz_mul_ui($N,   $m,   $qn);
                                Rmpz_mul_ui($SGN, $sig, $qn + 1);
                                if (above_threshold($N, $SGN)) {
                                    record($N, $SGN);
                                    last;
                                }
                            }
                        }
                    }
                    else {
                        for (; $qn <= $hn ; $qn += $ln) {
                            ++$walk_steps;
                            if (Rmpz_divisible_ui_p($N1, $qn + 1) && is_prime($qn)) {
                                Rmpz_mul_ui($N,   $m,   $qn);
                                Rmpz_mul_ui($SGN, $sig, $qn + 1);
                                if (above_threshold($N, $SGN)) {
                                    record($N, $SGN);
                                    last;
                                }
                            }
                        }
                    }
                }
                else {
                    Rmpz_set($Q, $F);
                    while (Rmpz_cmp($Q, $Q2) <= 0) {
                        ++$walk_steps;
                        Rmpz_add_ui($T3, $Q, 1);
                        if (Rmpz_divisible_p($N1, $T3) && z_is_prime($Q)) {
                            Rmpz_mul($N,   $m,   $Q);
                            Rmpz_mul($SGN, $sig, $T3);
                            if (above_threshold($N, $SGN)) {
                                record($N, $SGN);
                                last;
                            }
                        }
                        Rmpz_add($Q, $Q, $L);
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

    return sub ($Tn, $Td, $A_str, $Bmax_str) {

        Rmpz_set_str($TN, "$Tn", 10);
        Rmpz_set_str($TD, "$Td", 10);
        $logT = mpz_log($TN) - mpz_log($TD);

        my $A    = Rmpz_init_set_str("$A_str", 10);
        my $Bmax = defined($Bmax_str) ? Rmpz_init_set_str("$Bmax_str", 10) : undef;

        # First interval: [A, 2*A] (at least 2^16)
        my $upper = Rmpz_init();
        Rmpz_mul_2exp($upper, $A, 1);
        Rmpz_set_ui($upper, 1 << 16) if Rmpz_cmp_ui($upper, 1 << 16) < 0;

        Rmpz_set($upper, $Bmax) if defined($Bmax) && Rmpz_cmp($upper, $Bmax) > 0;

        while (1) {

            set_bound($upper);
            $have_best = 0;

            my $started = time();
            search_root($A);

            if ($verbose) {
                printf STDERR
                  "[%s, %s] ratio > %s/%s: nodes=%d dead=%d unique=%d forced=%d fact=%d walks=%d steps=%d div=%d ptab=%d (%.2f MB) ltab=%d time=%.3f s%s\n",
                  Rmpz_get_str($A, 10), Rmpz_get_str($upper, 10), $Tn, $Td, $visited, $dead_children, $unique_children,
                  $forced_nodes, $factorizations, $walks, $walk_steps, $divisor_runs, $prime_count,
                  length($prime_buf) / 1_048_576, $log_have_idx, time() - $started, ($have_best ? ' FOUND' : '');
            }

            if ($have_best) {
                return [Rmpz_init_set($best), Rmpz_init_set($best_sig)];
            }

            return undef if defined($Bmax) && Rmpz_cmp($upper, $Bmax) >= 0;

            # Intervals do not overlap: next starts above previous bound
            Rmpz_add_ui($A, $upper, 1);
            Rmpz_mul_2exp($upper, $upper, 1);
            Rmpz_set($upper, $Bmax) if defined($Bmax) && Rmpz_cmp($upper, $Bmax) > 0;
        }
    };
}

# ---------------------------------------------------------------------------
# Command-line interface
# ---------------------------------------------------------------------------

sub usage ($status = 0) {
    my $fh = $status ? *STDERR : *STDOUT;
    print {$fh} <<'USAGE';
Usage:
  perl abundant_lucas_carmichael_numbers.pl [options]

Find the smallest Lucas-Carmichael number n with sigma(n)/n > T (T = 2: the smallest
abundant Lucas-Carmichael number); with --records, generate the Lucas-Carmichael numbers
that have an abundancy index larger than all the smaller ones.

Options:
  --ratio=T         Abundancy threshold T: an integer, a decimal number or a fraction a/b (2)
  --min=N           Only numbers >= N are searched (1)
  --max=N           Inclusive upper bound of the search (default: unbounded doubling)
  --records         Print the records up to --max (default 2^58)
  --force-bits=N    Maximum bit length for forced cofactor factoring (128)
  --force-count=N   Always factor directly when at most N candidates remain (16)
  --force-ratio=X   Also factor directly when candidates <= X * estimated children
                    (0.75; 0 = use only --force-count)
  --step-div=N      Use divisors(m-1) when the last prime's progression has at least
                    N steps (64; 0 disables)
  --table-max=N     Maximum prime cached in the packed binary table (100000000)
  --verbose         Print statistics to STDERR
  --help            Show this help
USAGE
    exit $status;
}

# "2", "1.9" or "13/7"  ->  (numerator, denominator)
sub parse_ratio ($str) {

    if ($str =~ m{\A(\d+)\s*/\s*(\d+)\z}) {
        return ($1, $2);
    }

    if ($str =~ /\A(\d+)(?:\.(\d+))?\z/) {
        my ($int, $frac) = ($1, $2 // '');
        my $den = '1' . ('0' x length($frac));
        my $num = ($int . $frac) =~ s/\A0+(?=\d)//r;
        my $g   = gcd($num, $den);
        return (divint($num, $g), divint($den, $g));
    }

    die "Invalid --ratio: $str\n";
}

my $ratio       = '2';
my $min_str     = '1';
my $max_str     = undef;
my $records     = 0;
my $force_bits  = 128;
my $force_count = 16;
my $force_ratio = 0.75;
my $step_div    = 64;
my $table_max   = 100_000_000;
my $verbose     = 0;
my $help        = 0;

GetOptions(
           'ratio=s'       => \$ratio,
           'min=s'         => \$min_str,
           'max=s'         => \$max_str,
           'records!'      => \$records,
           'force-bits=i'  => \$force_bits,
           'force-count=i' => \$force_count,
           'force-ratio=f' => \$force_ratio,
           'step-div=i'    => \$step_div,
           'table-max=i'   => \$table_max,
           'verbose!'      => \$verbose,
           'help|h'        => \$help,
          )
  or usage(2);

usage(0) if $help;
usage(2) if @ARGV;

die "--min must be a positive integer\n" if $min_str                      !~ /\A\d+\z/ || $min_str eq '0';
die "--max must be a positive integer\n" if defined($max_str) && $max_str !~ /\A\d+\z/;

my $find = make_abundant_lucas_carmichael_solver(
                                                 force_bits  => $force_bits,
                                                 force_count => $force_count,
                                                 force_ratio => $force_ratio,
                                                 step_div    => $step_div,
                                                 table_max   => $table_max,
                                                 verbose     => $verbose,
                                                );

sub describe ($n, $sig) {
    my @f = factor_exp(Rmpz_get_str($n, 10));
    my $g = Rmpz_init();
    Rmpz_gcd($g, $n, $sig);
    my ($num, $den) = (Rmpz_init(), Rmpz_init());
    Rmpz_divexact($num, $sig, $g);
    Rmpz_divexact($den, $n,   $g);
    return ($num, $den, sprintf('%.8f', Rmpz_get_d($sig) / Rmpz_get_d($n)), join(' * ', map { $_->[1] > 1 ? "$_->[0]^$_->[1]" : $_->[0] } @f));
}

if ($records) {

    # Every term is the least Lucas-Carmichael number whose abundancy index exceeds the previous one
    my $limit = $max_str // '288230376151711744';    # 2^58
    my ($Tn, $Td) = (1, 1);
    my $from = $min_str;

    my @terms;

    while (1) {
        my $res = $find->($Tn, $Td, $from, $limit) or last;
        my ($n, $sig) = @$res;

        my ($num, $den, $approx, $fact) = describe($n, $sig);
        say Rmpz_get_str($n, 10), "  sigma/n = $approx";

        push @terms, Rmpz_get_str($n, 10);
        ($Tn, $Td) = (Rmpz_get_str($num, 10), Rmpz_get_str($den, 10));

        my $next = Rmpz_init();
        Rmpz_add_ui($next, $n, 1);
        $from = Rmpz_get_str($next, 10);
    }

    say '[', join(', ', @terms), ']';
}
else {
    my ($Tn, $Td) = parse_ratio($ratio);

    my $res = $find->($Tn, $Td, $min_str, $max_str);

    if ($res) {
        my ($n, $sig) = @$res;
        my ($num, $den, $approx, $fact) = describe($n, $sig);
        say "The smallest Lucas-Carmichael number with sigma(n)/n > $Tn/$Td", ($min_str ne '1' ? " (n >= $min_str)" : ''), ": ", Rmpz_get_str($n, 10);
        say "Factorization = $fact";
        say "sigma(n)/n    = $num/$den ($approx)";
    }
    else {
        say "There is no Lucas-Carmichael number with sigma(n)/n > $Tn/$Td in [$min_str, ", ($max_str // 'inf'), "].";
    }
}
