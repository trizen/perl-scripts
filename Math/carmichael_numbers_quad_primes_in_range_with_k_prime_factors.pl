#!/usr/bin/env perl

# Based on carmichael_numbers_in_range_mpz_fast.pl by Daniel "Trizen" Șuteu
# (12 November 2026; edit 16 November 2026; https://github.com/trizen)
#
# Modified to generate all Carmichael numbers c in [A, B] with exactly k
# distinct prime factors such that c-4, c-2, c+2, and c+4 are all primes.
#
# Modular properties used (since every Carmichael number satisfies c >= 561):
#   * {c-2, c, c+2} covers all residues mod 3 with c-2 > 3, so 3 | c.
#   * {c-4, c-2, c, c+2, c+4} covers all residues mod 5 with c-4 > 5, so 5 | c.
#   * By Korselt's criterion c is squarefree, so p_1 = 3, p_2 = 5, 4 | (c-1),
#     and every remaining prime factor p > 5 satisfies 3 \nmid (p-1) and
#     5 \nmid (p-1), i.e. p == 17, 23, or 29 (mod 30).
#   * k = 3 and k = 4 have no solutions (for k=4 the only candidate pair with
#     p_3, p_4 == 17, 23, 29 mod 30 is 15*47*89 = 62745, where c-4 = 62741
#     = 7 * 8963 is composite).
#   * Every remaining prime factor is == 2 (mod 3), so a product of rem
#     remaining primes is == (-1)^rem (mod 3); this lifts forced completion
#     from mod L to mod 3L and the terminal prime from mod L2 to mod 3L2.
#   * 7 \nmid c (since 7 == 1 mod 3) and c >= 15*17*23*29 = 170085 > q + 4 for
#     all primes q <= 997, so c == 1 or 6 (mod 7); when 7 \nmid L, forced
#     completion steps through only the 2 valid residues modulo 21L.
#   * For primes 11 <= q <= 997, c cannot be == +-2 or +-4 (mod q), and cannot
#     be == 0 (mod q) when q mod 30 is not in {17, 23, 29} (or when q < lo
#     and q \nmid m in forced completion).
#   * In the tail, writing p_k - 1 = (m2 - 1) / d: 3 \nmid d and 5 \nmid d
#     (since 15 | m2); if m2 mod 8 != 1 then d must also be odd (forced by
#     p_k odd when m2 == 3,7 mod 8, and by 4 | (c-1) when m2 == 5 mod 8), so
#     d >= 7 (or d >= 11 if m2 mod 7 != 1), tightening the upper bound on p_k.
#
# Usage:
#   perl carmichael_quad_in_range_mpz_fast.pl [options] A B k
#
# Options:
#   --force-bits=N    Factor cofactors only when q_max has at most N bits
#                     (default: 64; 0 disables forced completion)
#   --force-count=N   Always factor directly when at most N candidates remain
#                     (default: 16; 0 disables forced completion)
#   --force-ratio=X   Also factor directly whenever the number of candidates is
#                     at most X * (estimated number of allowed primes the
#                     ordinary loop would visit) (default: 0.75; 0 = only count)
#   --step-div=N      Use the divisors of (m-1) for the terminal prime when its
#                     progression has at least N steps (default: 64; 0 disables)
#   --verbose         Print search statistics to STDERR
#   --help            Show this help
#
# Requires Math::Prime::Util >= 0.74 (divisors($n, $limit)) and Math::GMPz.

use v5.36;
use strict;
use warnings;

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

# Multiplicative inverses modulo 7 (index 0 unused).
my @INV7 = (0, 1, 4, 5, 2, 3, 6);

# Build packed prime-product chunks (< 2^30 for 32/64-bit portability).
sub build_quad_chunks ($lo, $hi) {
    my @chunks;
    my $prod = 1;
    my @group;
    forprimes {
        my $q = $_;
        if ($prod > int(0x3fffffff / $q)) {
            push @chunks, [$prod, [@group]];
            $prod  = 1;
            @group = ();
        }
        $prod *= $q;
        my $r30 = $q % 30;
        push @group, [$q, ($r30 == 17 || $r30 == 23 || $r30 == 29) ? 1 : 0];
    }
    $lo, $hi;
    push @chunks, [$prod, [@group]] if @group;
    return @chunks;
}

my @QUAD_LOW_CHUNKS  = build_quad_chunks(11,  97);
my @QUAD_HIGH_CHUNKS = build_quad_chunks(101, 997);
my @QUAD_CHUNKS      = (@QUAD_LOW_CHUNKS, @QUAD_HIGH_CHUNKS);

# Flat list of primes 11..97 for incremental forced-completion sieving.
my @FC_PRIMES;
forprimes {
    my $q   = $_;
    my $r30 = $q % 30;
    push @FC_PRIMES, [$q, ($r30 == 17 || $r30 == 23 || $r30 == 29) ? 1 : 0];
}
11, 97;

# ---------------------------------------------------------------------------
# Small GMP and modular helpers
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
      if !defined($value) || $value !~ /\A\d+\z/;

    my $z = z_from_dec($value);
    die "$name is too large for a native unsigned integer\n"
      if !Rmpz_fits_ulong_p($z);

    return Rmpz_get_ui($z);
}

sub modinv_ui ($a, $m) {
    my ($t, $newt) = (0, 1);
    my ($r, $newr) = ($m, $a);
    while ($newr != 0) {
        my $q = int($r / $newr);
        ($t, $newt) = ($newt, $t - $q * $newt);
        ($r, $newr) = ($newr, $r - $q * $newr);
    }
    $t += $m if $t < 0;
    return $t;
}

sub next_allowed_prime ($p) {
    while (1) {
        $p = next_prime($p);
        my $r = $p % 30;
        return $p if $r == 17 || $r == 23 || $r == 29;
    }
}

sub passes_quad_chunks ($N, $chunks) {
    for my $chunk (@$chunks) {
        my $rem = Rmpz_fdiv_ui($N, $chunk->[0]);
        for my $info (@{$chunk->[1]}) {
            my ($q, $can_div) = @$info;
            my $r = $rem % $q;
            return 0 if $r == 2 || $r == 4 || $r == $q - 2 || $r == $q - 4;
            return 0 if !$can_div && $r == 0;
        }
    }
    return 1;
}

sub passes_quad_primes ($N, $S) {
    Rmpz_sub_ui($S, $N, 4);
    return 0 if !is_prime(Rmpz_fits_ulong_p($S) ? Rmpz_get_ui($S) : $S);
    Rmpz_add_ui($S, $S, 2);    # N - 2
    return 0 if !is_prime(Rmpz_fits_ulong_p($S) ? Rmpz_get_ui($S) : $S);
    Rmpz_add_ui($S, $S, 4);    # N + 2
    return 0 if !is_prime(Rmpz_fits_ulong_p($S) ? Rmpz_get_ui($S) : $S);
    Rmpz_add_ui($S, $S, 2);    # N + 4
    return 0 if !is_prime(Rmpz_fits_ulong_p($S) ? Rmpz_get_ui($S) : $S);
    return 1;
}

# ---------------------------------------------------------------------------
# Generate all k-factor Carmichael numbers c in [A, B] with c-4, c-2, c+2, c+4 prime.
# ---------------------------------------------------------------------------

sub generate_carmichael_quad ($A_input, $B_input, $k_input, $force_bits = 64, $force_count = 16, $verbose = 0, %opt) {

    die "A must be a decimal integer\n"
      if !defined($A_input) || "$A_input" !~ /\A[+-]?\d+\z/;
    die "B must be a decimal integer\n"
      if !defined($B_input) || "$B_input" !~ /\A[+-]?\d+\z/;

    die "k must be an integer >= 3\n"
      if !defined($k_input) || "$k_input" !~ /\A\d+\z/;

    my $k_z = z_from_dec($k_input);
    die "k is too large for native indexing\n"
      if !Rmpz_fits_ulong_p($k_z);
    my $k = Rmpz_get_ui($k_z);
    die "k must be an integer >= 3\n" if $k < 3;

    $force_bits  = parse_nonnegative_native('--force-bits',  $force_bits);
    $force_count = parse_nonnegative_native('--force-count', $force_count);

    my $force_ratio = $opt{force_ratio} // 0.75;
    my $step_div    = $opt{step_div}    // 64;

    die "--force-ratio must be a non-negative number\n" if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;
    $step_div = parse_nonnegative_native('--step-div', $step_div);

    my $started = time();

    (my $A_str = "$A_input") =~ s/\A\+//;
    (my $B_str = "$B_input") =~ s/\A\+//;

    my $A = z_from_dec($A_str);
    my $B = z_from_dec($B_str);

    my @results;
    return \@results if Rmpz_cmp($A, $B) > 0;

    if ($k == 3 || $k == 4) {
        if ($verbose) {
            my $elapsed = time() - $started;
            printf STDERR "k=%d, no solutions exist (proven), results=0, time=%.3f s\n", $k, $elapsed;
        }
        return \@results;
    }

    # prefix[j] = product of p_1=3, p_2=5, and the (j-2) smallest primes
    # congruent to 17, 23, or 29 (mod 30).
    my @prefix = (Rmpz_init_set_ui(1), Rmpz_init_set_ui(3), Rmpz_init_set_ui(15));
    my $p0     = 5;
    for my $j (3 .. $k) {
        $p0 = next_allowed_prime($p0);
        my $z = Rmpz_init();
        Rmpz_mul_ui($z, $prefix[$j - 1], $p0);
        return \@results if Rmpz_cmp($z, $B) > 0;
        push @prefix, $z;
    }

    # The bound A matters only if it is above the smallest possible product.
    my $A_matters = (Rmpz_cmp($A, $prefix[$k]) > 0) ? 1 : 0;
    Rmpz_set($A, $prefix[$k]) if !$A_matters;

    # Largest prime that can appear in a non-terminal position (depth >= 2).
    my ($tmp, $sieve_limit) = (Rmpz_init(), Rmpz_init_set_ui(17));
    for my $depth (2 .. $k - 2) {
        Rmpz_fdiv_q($tmp, $B, $prefix[$depth]);
        Rmpz_root($tmp, $tmp, $k - $depth);
        Rmpz_set($sieve_limit, $tmp) if Rmpz_cmp($tmp, $sieve_limit) > 0;
    }

    die "Range too large"
      if !Rmpz_fits_ulong_p($sieve_limit);

    my $sieve_max = Rmpz_get_ui($sieve_limit);

    # Allowed primes p >= 17 with p == 17, 23, or 29 (mod 30).
    # Append (k - 2) sentinels so qmin indexing never runs past the end.
    my @P;
    forprimes {
        my $r = $_ % 30;
        push @P, $_ if $r == 17 || $r == 23 || $r == 29;
    }
    17, $sieve_max;

    my $sentinel = $sieve_max;
    for (1 .. $k - 2) {
        $sentinel = next_allowed_prime($sentinel);
        push @P, $sentinel;
    }

    die "Internal error: insufficient primes generated by the sieve\n" if (@P < $k - 1);

    # Per-depth state (recursion starts at d = 2 with m = 15, L = lcm(2, 4) = 4).
    my @M  = map { Rmpz_init() } 0 .. $k;    # m
    my @LL = map { Rmpz_init() } 0 .. $k;    # lcm(p_i - 1)
    my @QM = map { Rmpz_init() } 0 .. $k;    # floor(B / m)
    my @QN = map { Rmpz_init() } 0 .. $k;    # lower bound for the cofactor
    my @AQ = map { Rmpz_init() } 0 .. $k;    # ceil(A / m)
    Rmpz_set_ui($M[2],  15);
    Rmpz_set_ui($LL[2], 4);

    my $NULL = $Math::GMPz::NULL;

    # Scratch values shared by all nodes (never needed across a recursive call).
    my ($F,  $F0, $F1, $L3, $S0,   $S1, $PER) = map { Rmpz_init() } 1 .. 7;
    my ($T,  $T2, $T3, $Q,  $N1,   $N,  $QS1) = map { Rmpz_init() } 1 .. 7;
    my ($L2, $M2, $H,  $LO, $M2M1, $TT, $NN)  = map { Rmpz_init() } 1 .. 7;

    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    my ($visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits) = (0) x 6;

    # Search node: m = $M[$d], L = $LL[$d]; $rem primes are still missing; they are
    # all >= $P[$i0] and congruent to 17, 23, or 29 (mod 30).
    sub ($d, $i0, $rem) {

        ++$visited_nodes;

        my $m    = $M[$d];
        my $L    = $LL[$d];
        my $qmax = $QM[$d];
        my $qmin = $QN[$d];
        my $aq   = $AQ[$d];

        Rmpz_fdiv_q($qmax, $B, $m);

        my $lo = $P[$i0];

        # Bound of the loop over primes: p^rem <= qmax. lo > hi means dead node.
        Rmpz_root($T, $qmax, $rem);
        my $hi = Rmpz_get_ui($T);    # fits: qmax^(1/rem) <= sieve_max
        return if $lo > $hi;

        # Lower bound for the cofactor using the smallest remaining allowed primes.
        Rmpz_set_ui($qmin, $lo);
        Rmpz_mul_ui($qmin, $qmin, $P[$i0 + $_]) for 1 .. $rem - 1;
        return if Rmpz_cmp($qmin, $qmax) > 0;

        if ($A_matters) {
            Rmpz_cdiv_q($aq, $A, $m);
            if (Rmpz_cmp($aq, $qmin) > 0) {
                Rmpz_set($qmin, $aq);
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }
        }

        # ---- forced completion -------------------------------------------
        # Every completion is c = m*Q with:
        #   Q == m^(-1) (mod L),
        #   Q == (-1)^rem (mod 3)        (since each p_j == 2 mod 3, and 3 \nmid L),
        #   m*Q == 1 or 6 (mod 7)        (since 7 \nmid c and c != +-2, +-4 mod 7).
        if ($force_ok) {

            Rmpz_invert($F, $m, $L) or die "Internal error: modular inverse does not exist\n";

            # Lift F from mod L to mod 3L using Q == (-1)^rem (mod 3).
            my $r3 = ($rem & 1) ? 2 : 1;
            my $f3 = Rmpz_fdiv_ui($F, 3);
            if ($f3 != $r3) {
                my $l3 = Rmpz_fdiv_ui($L, 3);           # 1 or 2
                my $t3 = (($r3 - $f3 + 3) * $l3) % 3;
                Rmpz_addmul_ui($F, $L, $t3);
            }
            Rmpz_mul_ui($L3, $L, 3);

            if (Rmpz_cmp($F, $qmin) < 0) {
                Rmpz_sub($T, $qmin, $F);
                Rmpz_cdiv_q($T, $T, $L3);
                Rmpz_addmul($F, $T, $L3);
            }

            return if Rmpz_cmp($F, $qmax) > 0;

            # Lift mod 3L to the 2-residue wheel (F0, F0 + S0) mod PER.
            if (Rmpz_fdiv_ui($L, 7) == 0) {

                # 7 | L already guarantees m*F == 1 (mod 7).
                Rmpz_set($F0, $F);
                Rmpz_set($S0, $L3);
                Rmpz_set($S1, $L3);
                Rmpz_mul_2exp($PER, $L3, 1);
            }
            else {
                my $m7       = Rmpz_fdiv_ui($m, 7);
                my $inv_m7   = $INV7[$m7];
                my $q7a      = $inv_m7;
                my $q7b      = 7 - $inv_m7;
                my $f7       = Rmpz_fdiv_ui($F, 7);
                my $inv_l3_7 = $INV7[Rmpz_fdiv_ui($L3, 7)];

                my $ta = (($q7a - $f7 + 7) * $inv_l3_7) % 7;
                my $tb = (($q7b - $f7 + 7) * $inv_l3_7) % 7;
                ($ta, $tb) = ($tb, $ta) if $ta > $tb;
                my $diff = $tb - $ta;

                Rmpz_set($F0, $F);
                Rmpz_addmul_ui($F0, $L3, $ta) if $ta;
                Rmpz_mul_ui($S0,  $L3, $diff);
                Rmpz_mul_ui($S1,  $L3, 7 - $diff);
                Rmpz_mul_ui($PER, $L3, 7);
            }

            return if Rmpz_cmp($F0, $qmax) > 0;

            Rmpz_sub($T, $qmax, $F0);
            Rmpz_fdiv_q($T, $T, $PER);

            if (Rmpz_fits_ulong_p($T) && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {

                # Cost model: only 3/8 of primes lie in {17, 23, 29} (mod 30).
                my $thr = $force_count;
                if ($force_ratio > 0) {
                    my $N_est = $hi > $lo ? (0.375 * ($hi / log($hi) - $lo / log($lo))) : 1;
                    $N_est = 1 if $N_est < 1;
                    my $by_cost = $force_ratio * $N_est;
                    $thr = $by_cost if $by_cost > $thr;
                }
                my $thr_int = int($thr);

                if (Rmpz_cmp_ui($T, $thr_int) < 0) {
                    my $cnt0 = Rmpz_get_ui($T) + 1;
                    my $cnt1 = 0;
                    Rmpz_add($F1, $F0, $S0);
                    if (Rmpz_cmp($F1, $qmax) <= 0) {
                        Rmpz_sub($T, $qmax, $F1);
                        Rmpz_fdiv_q($T, $T, $PER);
                        $cnt1 = Rmpz_get_ui($T) + 1;
                    }

                    if ($cnt1 <= $thr_int - $cnt0) {
                        my $total = $cnt0 + $cnt1;
                        ++$forced_nodes;

                        if ($total <= 8) {
                            Rmpz_set($Q, $F0);
                            for (my $idx = 0 ; $idx < $total ; ++$idx) {
                                Rmpz_add($Q, $Q, ($idx & 1) ? $S0 : $S1) if $idx > 0;

                                my $r5 = Rmpz_fdiv_ui($Q, 5);
                                next if $r5 == 0 || ($rem == 1 && $r5 == 1);

                                Rmpz_mul($N, $m, $Q);
                                next if !passes_quad_chunks($N, \@QUAD_CHUNKS);

                                ++$factorizations;
                                my $qs = Rmpz_fits_ulong_p($Q) ? Rmpz_get_ui($Q) : Rmpz_get_str($Q, 10);

                                if (is_rough($qs, $lo) and is_almost_prime($rem, $qs)) {
                                    my @f = factor_exp($qs);
                                    if (@f == $rem && $f[0][0] >= $lo) {
                                        my $ok = 1;
                                        Rmpz_sub_ui($N1, $N, 1);
                                        for my $pe (@f) {
                                            my ($s, $e) = @$pe;
                                            if ($e != 1) { $ok = 0; last }
                                            my $s30 = $s % 30;
                                            if ($s30 != 17 && $s30 != 23 && $s30 != 29) { $ok = 0; last }
                                            Rmpz_set_str($T3, "$s", 10);
                                            Rmpz_sub_ui($T3, $T3, 1);
                                            if (!Rmpz_divisible_p($N1, $T3)) { $ok = 0; last }
                                        }
                                        push @results, Rmpz_init_set($N)
                                          if $ok && passes_quad_primes($N, $QS1);
                                    }
                                }
                            }
                        }
                        else {
                            # Incremental residue sieve over primes 5 and 11..97.
                            my $r5   = Rmpz_fdiv_ui($F0, 5);
                            my $d5_0 = Rmpz_fdiv_ui($S0, 5);
                            my $d5_1 = Rmpz_fdiv_ui($S1, 5);

                            my (@s_q, @s_r, @s_d0, @s_d1, @s_bad);
                            for my $info (@FC_PRIMES) {
                                my ($q, $can_div) = @$info;
                                next if Rmpz_fdiv_ui($L, $q) == 0;
                                my $mq = Rmpz_fdiv_ui($m, $q);
                                next if $mq == 0;

                                my $inv = modinv_ui($mq, $q);
                                my @bad = (0) x $q;
                                $bad[(2 * $inv) % $q]        = 1;
                                $bad[(4 * $inv) % $q]        = 1;
                                $bad[(($q - 2) * $inv) % $q] = 1;
                                $bad[(($q - 4) * $inv) % $q] = 1;
                                $bad[0]                      = 1 if !$can_div || $q < $lo;

                                push @s_q,   $q;
                                push @s_r,   Rmpz_fdiv_ui($F0, $q);
                                push @s_d0,  Rmpz_fdiv_ui($S0, $q);
                                push @s_d1,  Rmpz_fdiv_ui($S1, $q);
                                push @s_bad, \@bad;
                            }

                            my $ns       = scalar(@s_q);
                            my $last_idx = 0;
                            my $par      = 0;
                            Rmpz_set($Q, $F0);

                            for (my $idx = 0 ; $idx < $total ; ++$idx) {
                                my $ok = ($r5 != 0 && ($rem > 1 || $r5 != 1));
                                if ($ok) {
                                    for (my $j = 0 ; $j < $ns ; ++$j) {
                                        if ($s_bad[$j][$s_r[$j]]) {
                                            $ok = 0;
                                            last;
                                        }
                                    }
                                }

                                if ($ok) {
                                    if ($idx != $last_idx) {
                                        my $delta = $idx - $last_idx;
                                        if ($last_idx & 1) {
                                            Rmpz_add($Q, $Q, $S1);
                                            --$delta;
                                        }
                                        Rmpz_addmul_ui($Q, $PER, $delta >> 1) if $delta >= 2;
                                        Rmpz_add($Q, $Q, $S0)                 if $delta & 1;
                                        $last_idx = $idx;
                                    }

                                    Rmpz_mul($N, $m, $Q);
                                    if (passes_quad_chunks($N, \@QUAD_HIGH_CHUNKS)) {
                                        ++$factorizations;
                                        my $qs = Rmpz_fits_ulong_p($Q) ? Rmpz_get_ui($Q) : Rmpz_get_str($Q, 10);

                                        if (is_rough($qs, $lo) and is_almost_prime($rem, $qs)) {
                                            my @f = factor_exp($qs);
                                            if (@f == $rem && $f[0][0] >= $lo) {
                                                my $good = 1;
                                                Rmpz_sub_ui($N1, $N, 1);
                                                for my $pe (@f) {
                                                    my ($s, $e) = @$pe;
                                                    if ($e != 1) { $good = 0; last }
                                                    my $s30 = $s % 30;
                                                    if ($s30 != 17 && $s30 != 23 && $s30 != 29) { $good = 0; last }
                                                    Rmpz_set_str($T3, "$s", 10);
                                                    Rmpz_sub_ui($T3, $T3, 1);
                                                    if (!Rmpz_divisible_p($N1, $T3)) { $good = 0; last }
                                                }
                                                push @results, Rmpz_init_set($N)
                                                  if $good && passes_quad_primes($N, $QS1);
                                            }
                                        }
                                    }
                                }

                                if ($par == 0) {
                                    $r5 += $d5_0;
                                    $r5 -= 5 if $r5 >= 5;
                                    for (my $j = 0 ; $j < $ns ; ++$j) {
                                        my $rj = $s_r[$j] + $s_d0[$j];
                                        $rj -= $s_q[$j] if $rj >= $s_q[$j];
                                        $s_r[$j] = $rj;
                                    }
                                    $par = 1;
                                }
                                else {
                                    $r5 += $d5_1;
                                    $r5 -= 5 if $r5 >= 5;
                                    for (my $j = 0 ; $j < $ns ; ++$j) {
                                        my $rj = $s_r[$j] + $s_d1[$j];
                                        $rj -= $s_q[$j] if $rj >= $s_q[$j];
                                        $s_r[$j] = $rj;
                                    }
                                    $par = 0;
                                }
                            }
                        }

                        return;
                    }
                }
            }
        }

        # ---- ordinary recursion ---------------------------------------------
        if ($rem > 2) {

            my $child_m   = $M[$d + 1];
            my $child_lcm = $LL[$d + 1];

            for (my $i = $i0 ; ; ++$i) {
                my $p = $P[$i];
                last if $p > $hi;
                my $pm1 = $p - 1;

                # p-1 must be coprime to m (a prime of m cannot divide both c and c-1).
                next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

                Rmpz_lcm_ui($child_lcm, $L, $pm1);

                # L divides c-1, hence L < c <= B.
                next if Rmpz_cmp($child_lcm, $B) >= 0;

                Rmpz_mul_ui($child_m, $m, $p);
                __SUB__->($d + 1, $i + 1, $rem - 1);
            }

            return;
        }

        # ---- tail: two primes left, p and the terminal prime p4 -------------------
        #
        # For m2 = m*p and L2 = 3 * lcm(L, p-1):
        #   p4 == m2^(-1) (mod lcm(L, p-1)),  p4 == 2 (mod 3),
        #   p4 mod 5 in {2,3,4},  m2*p4 == 1 or 6 (mod 7),
        #   (p4 - 1) | (m2 - 1),  p + 6 <= p4 <= floor(qmax / p).
        ++$tail_nodes;
        my $m_mod7 = Rmpz_fdiv_ui($m, 7);

        my $i;
        for ($i = $i0 ; ; ++$i) {
            my $p = $P[$i];
            last if $p > $hi;
            my $pm1 = $p - 1;

            Rmpz_lcm_ui($L2, $L, $pm1);
            Rmpz_mul_ui($M2, $m, $p);

            # m2 has no inverse modulo L2 iff gcd(m, p-1) != 1.
            Rmpz_invert($TT, $M2, $L2) or next;

            # Common case: the residue is already above the window.
            Rmpz_fdiv_q_ui($H, $qmax, $p);
            next if Rmpz_cmp($TT, $H) > 0;

            # Lift TT from mod L2 to mod 3*L2 enforcing p4 == 2 (mod 3).
            my $r3 = Rmpz_fdiv_ui($TT, 3);
            if ($r3 != 2) {
                my $l3 = Rmpz_fdiv_ui($L2, 3);    # 1 or 2
                my $t3 = ((2 - $r3) * $l3) % 3;
                Rmpz_addmul_ui($TT, $L2, $t3);
                next if Rmpz_cmp($TT, $H) > 0;
            }
            Rmpz_mul_ui($L2, $L2, 3);

            # ---- rare path: the lifted residue is inside the window ----
            Rmpz_sub_ui($M2M1, $M2, 1);
            my $m2_mod7 = ($m_mod7 * ($p % 7)) % 7;

            # Exactly one candidate (p4 = TT).
            Rmpz_add($T2, $TT, $L2);
            if (Rmpz_cmp($T2, $H) > 0) {
                next if Rmpz_cmp_ui($TT, $p + 5) <= 0;    # p4 >= p + 6 (also rules out p4 = 1)
                next if Rmpz_fdiv_ui($TT, 5) < 2;
                my $c7 = ($m2_mod7 * Rmpz_fdiv_ui($TT, 7)) % 7;
                next if $c7 != 1 && $c7 != 6;
                Rmpz_sub_ui($T2, $TT, 1);
                next if !Rmpz_divisible_p($M2M1, $T2);
                Rmpz_mul($NN, $M2, $TT);
                next if Rmpz_cmp($NN, $A) < 0;

                if (   passes_quad_chunks($NN, \@QUAD_CHUNKS)
                    && is_prime(Rmpz_fits_ulong_p($TT) ? Rmpz_get_ui($TT) : $TT)
                    && passes_quad_primes($NN, $QS1)) {
                    ++$terminal_hits;
                    push @results, Rmpz_init_set($NN);
                }
                next;
            }

            # Several candidates: tighten p4 <= floor((m2 - 1) / d_min) + 1.
            my $m2_mod8 = Rmpz_fdiv_ui($M2, 8);
            my $d_min   = ($m2_mod8 == 1) ? 2 : ($m2_mod7 != 1 ? 11 : 7);
            Rmpz_fdiv_q_ui($T2, $M2M1, $d_min);
            Rmpz_add_ui($T2, $T2, 1);
            Rmpz_set($H, $T2) if Rmpz_cmp($T2, $H) < 0;

            Rmpz_set_ui($LO, $p + 6);
            if ($A_matters) {
                Rmpz_cdiv_q_ui($T2, $aq, $p);
                Rmpz_set($LO, $T2) if Rmpz_cmp($T2, $LO) > 0;
            }

            if (Rmpz_cmp($TT, $LO) < 0) {
                Rmpz_sub($T2, $LO, $TT);
                Rmpz_cdiv_q($T2, $T2, $L2);
                Rmpz_addmul($TT, $T2, $L2);
            }
            next if Rmpz_cmp($TT, $H) > 0;

            Rmpz_sub($T2, $H, $TT);
            Rmpz_fdiv_q($T2, $T2, $L2);

            my $native = Rmpz_fits_ulong_p($M2M1) && Rmpz_fits_ulong_p($H) && Rmpz_fits_ulong_p($L2);

            # Many steps: enumerate the divisors of m2 - 1 instead.
            if (   $native
                && $step_div > 0
                && Rmpz_fits_ulong_p($T2)
                && Rmpz_get_ui($T2) >= $step_div) {
                my $Hn   = Rmpz_get_ui($H);
                my $Tn   = Rmpz_get_ui($TT);
                my $Ln   = Rmpz_get_ui($L2);
                my $chk7 = ($Ln % 7 != 0) ? 1 : 0;
                my ($q7a, $q7b) = $chk7 ? ($INV7[$m2_mod7], 7 - $INV7[$m2_mod7]) : (0, 0);

                foreach my $dv (divisors(Rmpz_get_ui($M2M1), $Hn - 1)) {
                    my $p4 = $dv + 1;
                    next if $p4 < $Tn;
                    last if $p4 > $Hn;
                    next if ($p4 - $Tn) % $Ln != 0;
                    next if $p4 % 5 < 2;
                    if ($chk7) {
                        my $r7 = $p4 % 7;
                        next if $r7 != $q7a && $r7 != $q7b;
                    }
                    Rmpz_mul_ui($NN, $M2, $p4);
                    if (   passes_quad_chunks($NN, \@QUAD_CHUNKS)
                        && is_prime($p4)
                        && passes_quad_primes($NN, $QS1)) {
                        ++$terminal_hits;
                        push @results, Rmpz_init_set($NN);
                    }
                }
                next;
            }

            # Few steps (native): walk the progression safely without UV overflow.
            if ($native) {
                my ($tn, $hn, $ln, $mn) = (Rmpz_get_ui($TT), Rmpz_get_ui($H), Rmpz_get_ui($L2), Rmpz_get_ui($M2M1));
                my $chk7 = ($ln % 7 != 0) ? 1 : 0;
                my ($q7a, $q7b) = $chk7 ? ($INV7[$m2_mod7], 7 - $INV7[$m2_mod7]) : (0, 0);

                for (; ;) {
                    if ($tn % 5 >= 2 && (!$chk7 || ($tn % 7) == $q7a || ($tn % 7) == $q7b)) {
                        if ($mn % ($tn - 1) == 0) {
                            Rmpz_mul_ui($NN, $M2, $tn);
                            if (   passes_quad_chunks($NN, \@QUAD_CHUNKS)
                                && is_prime($tn)
                                && passes_quad_primes($NN, $QS1)) {
                                ++$terminal_hits;
                                push @results, Rmpz_init_set($NN);
                            }
                        }
                    }
                    last if $hn - $tn < $ln;
                    $tn += $ln;
                }
                next;
            }

            # Non-native walk with incremental mod 5 / mod 7 filtering and lazy advance.
            my $t5   = Rmpz_fdiv_ui($TT, 5);
            my $l5   = Rmpz_fdiv_ui($L2, 5);
            my $chk7 = (Rmpz_fdiv_ui($L2, 7) != 0) ? 1                    : 0;
            my $t7   = $chk7                       ? Rmpz_fdiv_ui($TT, 7) : 0;
            my $l7   = $chk7                       ? Rmpz_fdiv_ui($L2, 7) : 0;
            my $q7a  = $chk7                       ? $INV7[$m2_mod7]      : 0;
            my $q7b  = $chk7                       ? 7 - $q7a             : 0;
            my $skip = 0;

            while (1) {
                if ($t5 >= 2 && (!$chk7 || $t7 == $q7a || $t7 == $q7b)) {
                    if ($skip) {
                        Rmpz_addmul_ui($TT, $L2, $skip);
                        $skip = 0;
                    }
                    last if Rmpz_cmp($TT, $H) > 0;
                    Rmpz_sub_ui($T2, $TT, 1);
                    if (Rmpz_divisible_p($M2M1, $T2)) {
                        Rmpz_mul($NN, $M2, $TT);
                        if (   passes_quad_chunks($NN, \@QUAD_CHUNKS)
                            && is_prime(Rmpz_fits_ulong_p($TT) ? Rmpz_get_ui($TT) : $TT)
                            && passes_quad_primes($NN, $QS1)) {
                            ++$terminal_hits;
                            push @results, Rmpz_init_set($NN);
                        }
                    }
                }
                ++$skip;
                $t5 += $l5;
                $t5 -= 5 if $t5 >= 5;
                if ($chk7) {
                    $t7 += $l7;
                    $t7 -= 7 if $t7 >= 7;
                }
            }
        }

        $tail_primes += $i - $i0;
        return;
      }
      ->(2, 0, $k - 2);

    @results = sort { Rmpz_cmp($a, $b) } @results;

    if ($verbose) {
        my $elapsed = time() - $started;
        printf STDERR "k=%d, sieve=%s, nodes=%d, tails=%d, tail_primes=%d, forced=%d, factorizations=%d, terminal=%d, results=%d, time=%.3f s\n",
          $k, $sieve_max, $visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits, scalar(@results), $elapsed;
    }

    return \@results;
}

# ---------------------------------------------------------------------------
# Command-line interface and examples
# ---------------------------------------------------------------------------

sub usage () {
    print <<'USAGE';
Usage:
  perl carmichael_quad_in_range_mpz_fast.pl [options] A B k

Generate every Carmichael number c with exactly k distinct prime factors
in the inclusive range [A, B] such that c-4, c-2, c+2, and c+4 are all prime.
A and B may be arbitrarily large decimal integers (the allowed prime list
needs primes up to about sqrt(B / 15 / 17 / 23 / ...), so very large B needs
a large k).

Options:
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when at most N candidates remain (16)
  --force-ratio=X   Also factor directly when candidates <= X * estimated loop
                    size (0.75; 0 = use only --force-count)
  --step-div=N      Use divisors(m-1) when the terminal progression has at
                    least N steps (64; 0 disables)
  --verbose         Print search statistics to STDERR
  --help            Show this help

With no positional arguments, run a quick example search up to 10^15.
A negative or "+"-prefixed A must follow "--" (e.g.: ... -- -50 1000 5).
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

$force_bits  = parse_nonnegative_native('--force-bits',  $force_bits);
$force_count = parse_nonnegative_native('--force-count', $force_count);

sub print_result ($label, $A, $B, $k, $force_bits, $force_count, $verbose) {
    say $label;
    my $numbers = generate_carmichael_quad(
                                           $A, $B, $k, $force_bits, $force_count, $verbose,
                                           force_ratio => $force_ratio,
                                           step_div    => $step_div,
                                          );
    say '[', join(', ', map { z_string($_) } @$numbers), ']';
}

if (!@ARGV) {
    my $from = 1;
    my $upto = powint(10, 15);

    foreach my $k (3 .. 8) {
        my @arr = @{generate_carmichael_quad($from, $upto, $k)};
        say "There are: ", scalar(@arr), " matching Carmichael numbers <= $upto with $k prime factors";
    }
}
else {
    die "Expected exactly three positional arguments: A B k\n" if @ARGV != 3;
    my ($A, $B, $k) = @ARGV;
    print_result("$k-factor Carmichael numbers c in [$A, $B] with c-4, c-2, c+2, c+4 prime:", $A, $B, $k, $force_bits, $force_count, $verbose);
}
