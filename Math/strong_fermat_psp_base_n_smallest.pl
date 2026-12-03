#!/usr/bin/env perl

# Generalized from Daniel "Trizen" Șuteu's strong_psp_base2_smallest.pl
#
# Compute the smallest strong pseudoprime to base n >= 2 with exactly n
# distinct prime factors.
#
# Compatible with 64-bit Perl + 32-bit GMP (where *_ui arguments must be < 2^32).
#
# Usage:
#   perl strong_psp_smallest.pl [options] n
#
# As a library:
#   my $psp = smallest_strong_fermat_psp($n, %opt);  # Math::GMPz
#
# Options:
#   --force-bits=N    Factor cofactors only when q_max has at most N bits
#                     (default: 64; 0 disables forced completion)
#   --force-count=N   Always factor directly when at most N candidates remain
#                     (default: 16; 0 disables forced completion)
#   --force-ratio=X   Also factor directly whenever the number of candidates is
#                     at most X * (estimated number of primes the ordinary loop
#                     would visit) (default: 0.75; 0 = use only --force-count)
#   --verbose         Print search statistics and factorization to STDERR
#   --help            Show this help
#
# Requires Math::Prime::Util >= 0.74 and Math::GMPz.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz        qw(:mpz);
use Math::Prime::Util qw(:all);

my $MAX_UI   = 4294967295;                  # 2^32 - 1: safe upper bound for GMP *_ui functions
my $IS_64BIT = (~0 > 4294967295) ? 1 : 0;

sub _to_mpz ($x, $name) {
    return Rmpz_init_set($x)         if ref($x) eq 'Math::GMPz';
    die "$name must be an integer\n" if !defined($x) || "$x" !~ /\A[+-]?\d+\z/;
    return Rmpz_init_set_str("$x", 10);
}

# ---------------------------------------------------------------------------
# Smallest strong pseudoprime to base $n with exactly $n distinct prime factors.
# ---------------------------------------------------------------------------

sub smallest_strong_fermat_psp ($n_in, %opt) {

    my $B_BASE = _to_mpz($n_in, 'n');
    die "n must be an integer >= 2\n" if Rmpz_cmp_ui($B_BASE, 2) < 0;
    die "n is too large\n"
      if !Rmpz_fits_ulong_p($B_BASE) && Rmpz_sizeinbase($B_BASE, 2) > ($IS_64BIT ? 62 : 30);

    my $k = Rmpz_fits_ulong_p($B_BASE) ? Rmpz_get_ui($B_BASE) : (0 + Rmpz_get_str($B_BASE, 10));

    my $force_bits  = $opt{force_bits}  // 64;
    my $force_count = $opt{force_count} // 16;
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $verbose     = $opt{verbose}     // 0;

    die "force_bits must be a non-negative integer\n"  if $force_bits  !~ /\A\d+\z/;
    die "force_count must be a non-negative integer\n" if $force_count !~ /\A\d+\z/;
    die "force_ratio must be a non-negative number\n"  if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;

    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    # ---- state ----------------------------------------------------------------

    my $NULL = $Math::GMPz::NULL;
    my $best;
    my $best_gen = 0;

    my $A_curr = Rmpz_init();
    my $B      = Rmpz_init();

    # Odd primes p (with p !| b) and ord_p(b) split by t = v_2(ord_p(b));
    # Wieferich primes to base b seen so far: [$p, $emax, $z, $t].
    my (@CP, @CZ, @WIEF);
    my $have = 2;    # all primes <= $have are in the tables

    # Current class t: v_2(ord_p(b)) = t is tested as b^(d_p * 2^ce) == cr (mod p),
    # where d_p is the odd part of p-1 (ce = 0, cr = 1 for t = 0; ce = t-1, cr = -1 for t >= 1).
    my ($ce, $cr) = (0, 1);

    my ($visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits) = (0) x 6;

    # Scratch values shared by all nodes; ($U1, $U2) are reserved exclusively for z_*_uv helpers
    my ($T,  $T2, $T3, $F,  $Q,    $N1, $N,  $R, $C1, $C2) = map { Rmpz_init() } 1 .. 10;
    my ($L2, $M2, $H,  $LO, $M2M1, $TT, $NN, $S) = map { Rmpz_init() } 1 .. 8;
    my ($U1, $U2) = (Rmpz_init(), Rmpz_init());

    # ---- 32-bit GMP / 64-bit Perl UV bridge helpers ---------------------------

    my sub z_fits_uv ($z) {
        return 1 if Rmpz_fits_ulong_p($z);
        return 0 if !$IS_64BIT || Rmpz_sgn($z) < 0;
        return Rmpz_sizeinbase($z, 2) <= 64 ? 1 : 0;
    }

    my sub z_get_uv ($z) {
        return Rmpz_get_ui($z) if Rmpz_fits_ulong_p($z);
        return 0 + Rmpz_get_str($z, 10);
    }

    my sub z_set_uv ($rop, $u) {
        if ($u <= $MAX_UI) {
            Rmpz_set_ui($rop, $u);
        }
        else {
            Rmpz_set_str($rop, "$u", 10);
        }
    }

    my sub z_mul_uv ($rop, $a, $u) {
        if ($u <= $MAX_UI) {
            Rmpz_mul_ui($rop, $a, $u);
        }
        else {
            Rmpz_set_str($U1, "$u", 10);
            Rmpz_mul($rop, $a, $U1);
        }
    }

    my sub z_fdiv_uv ($a, $u) {
        return Rmpz_fdiv_ui($a, $u) if $u <= $MAX_UI;
        Rmpz_set_str($U1, "$u", 10);
        Rmpz_fdiv_r($U2, $a, $U1);
        return z_get_uv($U2);
    }

    my sub z_fdiv_q_uv ($rop, $a, $u) {
        if ($u <= $MAX_UI) {
            Rmpz_fdiv_q_ui($rop, $a, $u);
        }
        else {
            Rmpz_set_str($U1, "$u", 10);
            Rmpz_fdiv_q($rop, $a, $U1);
        }
    }

    my sub z_cdiv_q_uv ($rop, $a, $u) {
        if ($u <= $MAX_UI) {
            Rmpz_cdiv_q_ui($rop, $a, $u);
        }
        else {
            Rmpz_set_str($U1, "$u", 10);
            Rmpz_cdiv_q($rop, $a, $U1);
        }
    }

    my sub z_divisible_uv_p ($a, $u) {
        return Rmpz_divisible_ui_p($a, $u) if $u <= $MAX_UI;
        Rmpz_set_str($U1, "$u", 10);
        return Rmpz_divisible_p($a, $U1);
    }

    my sub z_gcd_uv_ne_1 ($a, $u) {
        return Rmpz_gcd_ui($NULL, $a, $u) != 1 if $u <= $MAX_UI;
        Rmpz_set_str($U1, "$u", 10);
        Rmpz_gcd($U2, $a, $U1);
        return Rmpz_cmp_ui($U2, 1) != 0;
    }

    my sub z_lcm_uv ($rop, $a, $u) {
        if ($u <= $MAX_UI) {
            Rmpz_lcm_ui($rop, $a, $u);
        }
        else {
            Rmpz_set_str($U1, "$u", 10);
            Rmpz_lcm($rop, $a, $U1);
        }
    }

    my sub z_uv_pow_ui ($rop, $u, $e) {
        if ($u <= $MAX_UI) {
            Rmpz_ui_pow_ui($rop, $u, $e);
        }
        else {
            Rmpz_set_str($U1, "$u", 10);
            Rmpz_pow_ui($rop, $U1, $e);
        }
    }

    # ---- helpers --------------------------------------------------------------

    my sub record ($cand) {
        return 0 if Rmpz_cmp($cand, $A_curr) < 0 || Rmpz_cmp($cand, $B) > 0;
        if (!defined($best) || Rmpz_cmp($cand, $best) < 0) {
            $best = Rmpz_init_set($cand) if !defined($best);
            Rmpz_set($best, $cand);
            Rmpz_sub_ui($B, $best, 1);
            ++$best_gen;
            return 1;
        }
        return 0;
    }

    my sub inv_mod ($rop, $a, $mod) {
        if (Rmpz_cmp_ui($mod, 1) == 0) {
            Rmpz_set_ui($rop, 1);
            return 1;
        }
        return Rmpz_invert($rop, $a, $mod);
    }

    my sub z_is_prime ($z) {
        return is_prime(z_fits_uv($z) ? z_get_uv($z) : Rmpz_get_str($z, 10));
    }

    # v_2(ord_p(b)) == t for a native odd prime p (< 2^64)
    my sub class_ok_uv ($p) {
        my $bp = z_fdiv_uv($B_BASE, $p);
        return 0 if $bp == 0;
        my $tv = valuation($p - 1, 2);
        return 0 if $tv <= $ce;
        my $x = powmod($bp, ($p - 1) >> ($tv - $ce), $p);
        return $cr == 1 ? ($x == 1) : ($x == $p - 1);
    }

    # v_2(ord_z(b)) == t for an mpz prime z
    my sub class_ok_z ($z) {
        Rmpz_sub_ui($C1, $z, 1);
        my $tv = Rmpz_scan1($C1, 0);
        return 0 if $tv <= $ce;
        Rmpz_fdiv_q_2exp($C1, $C1, $tv - $ce);
        Rmpz_powm($C2, $B_BASE, $C1, $z);
        return (Rmpz_cmp_ui($C2, 1) == 0) if $cr == 1;
        Rmpz_add_ui($C2, $C2, 1);
        return (Rmpz_cmp($C2, $z) == 0);
    }

    # Largest e >= 1 with b^z == 1 (mod p^e), where z = ord_p(b). e >= 2: base-b Wieferich prime.
    my sub wieferich_exp ($p, $z) {

        if ($IS_64BIT && $p < 4294967296) {    # p*p fits into 64-bit Perl UV
            my $p2  = $p * $p;
            my $bp2 = z_fdiv_uv($B_BASE, $p2);
            return 1 if powmod($bp2, $z, $p2) != 1;
        }

        my $pe = Rmpz_init();
        my $zz = Rmpz_init();
        my $r  = Rmpz_init();
        z_set_uv($pe, $p);
        z_set_uv($zz, $z);
        my $e = 1;

        while (1) {
            z_mul_uv($pe, $pe, $p);
            Rmpz_powm($r, $B_BASE, $zz, $pe);
            last if Rmpz_cmp_ui($r, 1) != 0;
            ++$e;
        }

        return $e;
    }

    my sub extend_primes ($limit) {
        return if $limit <= $have;

        foreach my $p (@{primes($have + 1, $limit)}) {
            my $bp = z_fdiv_uv($B_BASE, $p);
            next if $bp == 0;    # p divides b, so gcd(n, b) != 1
            my $z = znorder($bp, $p);
            my $t = valuation($z, 2);
            push @{$CP[$t]}, $p;
            push @{$CZ[$t]}, $z;
            my $e = wieferich_exp($p, $z);
            push @WIEF, [$p, $e, $z, $t] if $e > 1;
        }

        $have = $limit;
    }

    # Largest prime that can appear in a non-terminal position, given prefix[j] = the
    # smallest possible value of m after j primes; extends the prime tables up to it.
    my sub sieve_for ($prefix, $c) {
        return 2 if $c < 2;

        my $limit = Rmpz_init_set_ui(3);
        for my $depth (0 .. $c - 2) {
            Rmpz_fdiv_q($T, $B, $prefix->[$depth]);
            Rmpz_root($T, $T, $c - $depth);
            Rmpz_set($limit, $T) if Rmpz_cmp($T, $limit) > 0;
        }

        die "Range too large\n" if Rmpz_sizeinbase($limit, 2) > ($IS_64BIT ? 63 : 31);

        my $s = z_get_uv($limit);
        extend_primes($s);
        return $s;
    }

    # ---- search of all numbers n = mbase * q in [A, B] inside class $t, where
    # mbase = prod w^e (Wieferich powers, r distinct primes) and q is a squarefree product
    # of c = k - r primes of the class that do not divide mbase.

    my sub search_combo ($t, $A_floor, $mbase, $L0, $r) {

        my $c = $k - $r;
        return if $c < 0;
        return if Rmpz_cmp($mbase, $B) > 0;

        Rmpz_gcd($T, $mbase, $L0);
        return if Rmpz_cmp_ui($T, 1) != 0;

        # c == 0: n = mbase itself has k distinct Wieferich prime factors (all e >= 2)
        if ($c == 0) {
            record($mbase);
            return;
        }

        my $m_nontrivial = (Rmpz_cmp_ui($mbase, 1) > 0) ? 1 : 0;

        # c == 1: n = mbase * q for a single terminal prime q in class $t
        if ($c == 1) {
            my $qmax = $T;
            my $qmin = $T2;
            my $aq   = $T3;

            Rmpz_fdiv_q($qmax, $B, $mbase);
            Rmpz_set_ui($qmin, 3);

            if (Rmpz_cmp($A_floor, $mbase) > 0) {
                Rmpz_cdiv_q($aq, $A_floor, $mbase);
                Rmpz_set($qmin, $aq) if Rmpz_cmp($aq, $qmin) > 0;
            }

            return if Rmpz_cmp($qmin, $qmax) > 0;

            inv_mod($TT, $mbase, $L0) or return;
            return if Rmpz_cmp($TT, $qmax) > 0;

            if (Rmpz_tstbit($L0, 0)) {
                Rmpz_add($TT, $TT, $L0) if !Rmpz_tstbit($TT, 0);
                Rmpz_mul_2exp($S, $L0, 1);
            }
            else {
                Rmpz_set($S, $L0);
            }

            if (Rmpz_cmp($TT, $qmin) < 0) {
                Rmpz_sub($C1, $qmin, $TT);
                Rmpz_cdiv_q($C1, $C1, $S);
                Rmpz_addmul($TT, $C1, $S);
            }
            return if Rmpz_cmp($TT, $qmax) > 0;

            Rmpz_sub_ui($M2M1, $mbase, 1);

            my $uv_bits = $IS_64BIT ? 63 : 31;
            if (   z_fits_uv($M2M1)
                && Rmpz_sizeinbase($qmax, 2) <= $uv_bits
                && Rmpz_sizeinbase($S,    2) <= $uv_bits) {
                my ($tn, $hn, $sn, $en) = (z_get_uv($TT), z_get_uv($qmax), z_get_uv($S), z_get_uv($M2M1));
                for (; $tn <= $hn ; $tn += $sn) {
                    my $bp = z_fdiv_uv($B_BASE, $tn);
                    next if $bp == 0;
                    if (powmod($bp, $en, $tn) == 1 and is_prime($tn) and class_ok_uv($tn)) {
                        next if ($m_nontrivial && z_divisible_uv_p($mbase, $tn));
                        z_mul_uv($NN, $mbase, $tn);
                        ++$terminal_hits;
                        last if record($NN);
                    }
                }
            }
            else {
                while (Rmpz_cmp($TT, $qmax) <= 0) {
                    Rmpz_powm($R, $B_BASE, $M2M1, $TT);
                    if (   Rmpz_cmp_ui($R, 1) == 0
                        && !($m_nontrivial && Rmpz_divisible_p($mbase, $TT))
                        && z_is_prime($TT)
                        && class_ok_z($TT)) {
                        Rmpz_mul($NN, $mbase, $TT);
                        ++$terminal_hits;
                        last if record($NN);
                    }
                    Rmpz_add($TT, $TT, $S);
                }
            }

            return;
        }

        # c >= 2: prefix[j] = mbase * (product of the j smallest allowed primes)
        my @prefix = (Rmpz_init_set($mbase));
        my $p0     = 2;
        for my $j (1 .. $c) {
            do { $p0 = next_prime($p0) } while (   z_divisible_uv_p($mbase, $p0)
                                                || z_divisible_uv_p($L0,     $p0)
                                                || z_divisible_uv_p($B_BASE, $p0));
            my $z = Rmpz_init();
            z_mul_uv($z, $prefix[$j - 1], $p0);
            return if Rmpz_cmp($z, $B) > 0;
            push @prefix, $z;
        }

        # The bound A matters only if it is above the smallest possible value.
        my $A         = Rmpz_init_set($A_floor);
        my $A_matters = (Rmpz_cmp($A, $prefix[$c]) > 0) ? 1 : 0;
        Rmpz_set($A, $prefix[$c]) if !$A_matters;

        my $sieve_max = sieve_for(\@prefix, $c);

        # Allowed primes of the class (and their orders); the last element is a sentinel
        # larger than every loop bound (and a lower bound for every prime not in the list).
        my (@P, @Z);
        {
            my $cp = $CP[$t] // [];
            my $cz = $CZ[$t] // [];
            for my $i (0 .. $#$cp) {
                my $p = $cp->[$i];
                last if $p > $sieve_max;
                next if $m_nontrivial && (z_divisible_uv_p($mbase, $p) || z_divisible_uv_p($L0, $p));
                push @P, $p;
                push @Z, $cz->[$i];
            }
            push @P, $sieve_max + 1;
            push @Z, 1;
        }

        # Per-depth state
        my @M  = map { Rmpz_init() } 0 .. $c;    # m
        my @LL = map { Rmpz_init() } 0 .. $c;    # lcm(z_p)
        my @QM = map { Rmpz_init() } 0 .. $c;    # floor(B / m)
        my @QN = map { Rmpz_init() } 0 .. $c;    # lower bound for the cofactor
        my @AQ = map { Rmpz_init() } 0 .. $c;    # ceil(A / m)
        Rmpz_set($M[0],  $mbase);
        Rmpz_set($LL[0], $L0);

        # Search node: m = $M[$d], L = $LL[$d]; $rem primes are still missing; they are
        # all >= $P[$i0].
        my $search = sub ($d, $i0, $rem) {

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
            my $hi = z_get_uv($T);    # fits: qmax^(1/rem) <= sieve limit
            return if $lo > $hi;

            # Lower bound for the cofactor: the product of the next primes of the class
            z_set_uv($qmin, $lo);
            z_mul_uv($qmin, $qmin, $P[$i0 + $_ > $#P ? $#P : $i0 + $_]) for 1 .. $rem - 1;
            return if Rmpz_cmp($qmin, $qmax) > 0;

            if ($A_matters) {
                Rmpz_cdiv_q($aq, $A, $m);
                if (Rmpz_cmp($aq, $qmin) > 0) {
                    Rmpz_set($qmin, $aq);
                    return if Rmpz_cmp($qmin, $qmax) > 0;
                }
            }

            # ---- forced completion -------------------------------------------
            # Every completion is n = m*q with m*q == 1 (mod L), i.e.
            # q = F + t*L, where F = m^(-1) mod L.
            if ($force_ok && Rmpz_cmp_ui($L, 1) > 0) {

                Rmpz_invert($F, $m, $L) or die "Internal error: modular inverse does not exist\n";

                if (Rmpz_cmp($F, $qmin) < 0) {
                    Rmpz_sub($T, $qmin, $F);
                    Rmpz_cdiv_q($T, $T, $L);
                    Rmpz_addmul($F, $T, $L);
                }

                return if Rmpz_cmp($F, $qmax) > 0;    # no candidate at all

                Rmpz_sub($T, $qmax, $F);
                Rmpz_fdiv_q($T, $T, $L);

                if (Rmpz_sizeinbase($T, 2) <= ($IS_64BIT ? 63 : 31) && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {

                    my $cnt = z_get_uv($T) + 1;

                    # Cost model: factoring one candidate costs about as much as visiting
                    # one prime of the ordinary loop; estimate how many primes that is.
                    my $thr = $force_count;
                    if ($force_ratio > 0) {
                        my $N_est = $hi > $lo ? ($hi / log($hi) - $lo / log($lo > 2 ? $lo : 3)) : 1;
                        $N_est = 1 if $N_est < 1;
                        my $by_cost = $force_ratio * $N_est;
                        $thr = $by_cost if $by_cost > $thr;
                    }

                    if ($cnt <= $thr) {

                        ++$forced_nodes;
                        Rmpz_set($Q, $F);

                        while (Rmpz_cmp($Q, $qmax) <= 0) {
                            ++$factorizations;

                            my $qs = z_fits_uv($Q) ? z_get_uv($Q) : Rmpz_get_str($Q, 10);

                            if (is_rough($qs, $lo) and is_almost_prime($rem, $qs)) {
                                my @f = factor_exp($qs);
                                if (@f == $rem && $f[0][0] >= $lo) {
                                    my $ok = 1;
                                    Rmpz_mul($N, $m, $Q);
                                    Rmpz_sub_ui($N1, $N, 1);
                                    for my $pe (@f) {
                                        my ($s, $e) = @$pe;
                                        if ($e != 1) { $ok = 0; last }
                                        Rmpz_set_str($T3, "$s", 10);
                                        if ($m_nontrivial && Rmpz_divisible_p($mbase, $T3)) { $ok = 0; last }
                                        if (!class_ok_z($T3))                               { $ok = 0; last }    # v_2(ord_s(b)) = t
                                        Rmpz_powm($R, $B_BASE, $N1, $T3);                                        # ord_s(b) | n-1
                                        if (Rmpz_cmp_ui($R, 1) != 0) { $ok = 0; last }
                                    }
                                    last if $ok && record($N);
                                }
                            }
                            Rmpz_add($Q, $Q, $L);
                        }
                        return;
                    }
                }
            }

            # ---- ordinary recursion ---------------------------------------------
            if ($rem > 2) {

                my $child_m   = $M[$d + 1];
                my $child_lcm = $LL[$d + 1];
                my $gen       = $best_gen;

                for (my $i = $i0 ; ; ++$i) {
                    if ($gen != $best_gen) {
                        $gen = $best_gen;
                        Rmpz_fdiv_q($qmax, $B, $m);
                        Rmpz_root($T, $qmax, $rem);
                        $hi = z_get_uv($T);
                    }
                    my $p = $P[$i];
                    last if $p > $hi;
                    my $z = $Z[$i];

                    # z must be coprime to m (a prime of m cannot divide both n and n-1)
                    next if z_gcd_uv_ne_1($m, $z);

                    z_lcm_uv($child_lcm, $L, $z);

                    # L divides n-1, hence L < n <= B
                    next if Rmpz_cmp($child_lcm, $B) >= 0;

                    z_mul_uv($child_m, $m, $p);
                    __SUB__->($d + 1, $i + 1, $rem - 1);
                }

                return;
            }

            # ---- tail: two primes left, p and the terminal prime q --------------------
            #
            # For m2 = m*p and L2 = lcm(L, z_p):
            #   q == m2^(-1) (mod L2),   b^(m2-1) == 1 (mod q),   p < q <= floor(qmax / p),
            #   and q belongs to the class
            # (z_q | q-1, so z_q | m2*q - 1  <=>  z_q | m2 - 1  <=>  q | b^(m2-1) - 1)
            ++$tail_nodes;

            my $uv_bits = $IS_64BIT ? 63 : 31;
            my $gen     = $best_gen;
            my $i;
            for ($i = $i0 ; ; ++$i) {
                if ($gen != $best_gen) {
                    $gen = $best_gen;
                    Rmpz_fdiv_q($qmax, $B, $m);
                    Rmpz_root($T, $qmax, 2);
                    $hi = z_get_uv($T);
                }
                my $p = $P[$i];
                last if $p > $hi;

                z_lcm_uv($L2, $L, $Z[$i]);
                z_mul_uv($M2, $m, $p);

                # m2 has no inverse modulo L2 exactly when gcd(m, z_p) != 1: such primes are
                # rejected here, so no separate gcd test is needed in this loop.
                inv_mod($TT, $M2, $L2) or next;

                # common case: the residue is above the window -> no terminal prime
                z_fdiv_q_uv($H, $qmax, $p);
                next if Rmpz_cmp($TT, $H) > 0;

                # ---- rare path: the residue is inside the window ----

                # q is odd: with an odd modulus only every second term of the progression is
                if (Rmpz_tstbit($L2, 0)) {
                    Rmpz_add($TT, $TT, $L2) if !Rmpz_tstbit($TT, 0);
                    Rmpz_mul_2exp($S, $L2, 1);
                }
                else {
                    Rmpz_set($S, $L2);
                }

                z_set_uv($LO, $p + 2);
                if ($A_matters) {
                    z_cdiv_q_uv($T2, $aq, $p);
                    Rmpz_set($LO, $T2) if Rmpz_cmp($T2, $LO) > 0;
                }

                if (Rmpz_cmp($TT, $LO) < 0) {
                    Rmpz_sub($T2, $LO, $TT);
                    Rmpz_cdiv_q($T2, $T2, $S);
                    Rmpz_addmul($TT, $T2, $S);
                }
                next if Rmpz_cmp($TT, $H) > 0;

                Rmpz_sub_ui($M2M1, $M2, 1);

                if (   z_fits_uv($M2M1)
                    && Rmpz_sizeinbase($H, 2) <= $uv_bits
                    && Rmpz_sizeinbase($S, 2) <= $uv_bits) {
                    my ($tn, $hn, $sn, $en) = (z_get_uv($TT), z_get_uv($H), z_get_uv($S), z_get_uv($M2M1));
                    for (; $tn <= $hn ; $tn += $sn) {
                        my $bp = z_fdiv_uv($B_BASE, $tn);
                        next if $bp == 0;
                        if (powmod($bp, $en, $tn) == 1 and is_prime($tn) and class_ok_uv($tn)) {
                            next if ($m_nontrivial && z_divisible_uv_p($mbase, $tn));
                            z_mul_uv($NN, $M2, $tn);
                            ++$terminal_hits;
                            last if record($NN);
                        }
                    }
                }
                else {
                    while (Rmpz_cmp($TT, $H) <= 0) {
                        Rmpz_powm($R, $B_BASE, $M2M1, $TT);
                        if (   Rmpz_cmp_ui($R, 1) == 0
                            && !($m_nontrivial && Rmpz_divisible_p($mbase, $TT))
                            && z_is_prime($TT)
                            && class_ok_z($TT)) {
                            Rmpz_mul($NN, $M2, $TT);
                            ++$terminal_hits;
                            last if record($NN);
                        }
                        Rmpz_add($TT, $TT, $S);
                    }
                }
            }

            $tail_primes += $i - $i0;
            return;
        };

        $search->(0, 0, $c);

        return;
    }

    # ---- one class: the squarefree numbers and the numbers divisible by some w^e --------

    my $one = Rmpz_init_set_ui(1);

    my sub search_class ($t, $A) {

        # squarefree numbers
        search_combo($t, $A, $one, $one, 0);

        # numbers divisible by w^e (e >= 2) for some Wieferich primes w of this class
        my @combos = ([$one, $one, 0]);

        foreach my $w (@WIEF) {
            my ($p, $emax, $z, $wt) = @$w;
            next if $wt != $t;
            my @new;
            foreach my $cb (@combos) {
                my ($m0, $l0, $r) = @$cb;
                next if $r + 1 > $k;
                for my $e (2 .. $emax) {
                    my $nm = Rmpz_init();
                    z_uv_pow_ui($nm, $p, $e);
                    Rmpz_mul($nm, $nm, $m0);
                    last if Rmpz_cmp($nm, $B) > 0;
                    my $nl = Rmpz_init();
                    z_set_uv($nl, $z);
                    Rmpz_lcm($nl, $nl, $l0);
                    push @new, [$nm, $nl, $r + 1];
                }
            }
            push @combos, @new;
        }

        shift @combos;    # the squarefree run is done

        foreach my $cb (@combos) {
            last if defined($best) && Rmpz_cmp($cb->[0], $B) > 0;
            search_combo($t, $A, @$cb);
        }
    }

    # ---- main: progressive window search -----------------------------------------------

    my $started = time();

    # prefix0[j] = product of the j smallest odd primes not dividing n
    my @prefix0 = (Rmpz_init_set_ui(1));
    {
        my $p = 2;
        for my $j (1 .. $k) {
            do { $p = next_prime($p) } while z_divisible_uv_p($B_BASE, $p);
            my $z = Rmpz_init();
            z_mul_uv($z, $prefix0[$j - 1], $p);
            push @prefix0, $z;
        }
    }

    Rmpz_set($A_curr, $prefix0[$k]);
    Rmpz_mul_ui($B, $A_curr, 16);
    Rmpz_set_ui($B, 4096) if Rmpz_cmp_ui($B, 4096) < 0;

    while (!defined($best)) {

        # Extend prime and Wieferich tables for [A_curr, B]
        sieve_for(\@prefix0, $k);

        for my $t (0 .. $#CP) {
            last if $t * $k >= Rmpz_sizeinbase($B, 2);    # primes of class t are > 2^t
            next if !defined($CP[$t]);

            if ($t == 0) { ($ce, $cr) = (0, 1) }
            else         { ($ce, $cr) = ($t - 1, -1) }

            search_class($t, $A_curr);
            last if Rmpz_cmp($A_curr, $B) > 0;
        }

        last if defined($best);

        Rmpz_add_ui($A_curr, $B, 1);
        Rmpz_mul_ui($B, $B, 16);
    }

    if ($verbose) {
        printf STDERR "n=%s smallest=%s nodes=%d tails=%d tail_primes=%d forced=%d factorizations=%d terminal=%d time=%.3f s\n",
          Rmpz_get_str($B_BASE, 10), Rmpz_get_str($best, 10),
          $visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits, time() - $started;
    }

    return $best;
}

# ---------------------------------------------------------------------------
# Command-line interface
# ---------------------------------------------------------------------------

sub usage ($status = 0) {
    my $fh = $status ? *STDERR : *STDOUT;
    print {$fh} <<'USAGE';
Usage:
  perl strong_psp_smallest.pl [options] n

Compute the smallest strong pseudoprime to base n >= 2 with exactly n distinct
prime factors.

Options:
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when at most N candidates remain (16)
  --force-ratio=X   Also factor directly when candidates <= X * estimated loop
                    size (0.75; 0 = use only --force-count)
  --verbose         Print search statistics and factorization to STDERR
  --help            Show this help
USAGE
    exit $status;
}

my $force_bits  = 64;
my $force_count = 16;
my $force_ratio = 0.75;
my $verbose     = 0;
my $help        = 0;

GetOptions(
           'force-bits=i'  => \$force_bits,
           'force-count=i' => \$force_count,
           'force-ratio=f' => \$force_ratio,
           'verbose!'      => \$verbose,
           'help|h'        => \$help,
          )
  or usage(2);

usage(0) if $help;
usage(2) if @ARGV != 1;

my ($n) = @ARGV;

my $term = smallest_strong_fermat_psp(
                                      $n,
                                      force_bits  => $force_bits,
                                      force_count => $force_count,
                                      force_ratio => $force_ratio,
                                      verbose     => $verbose,
                                     );

say $term;
say STDERR "  $term = ", join(' * ', map { $_->[1] > 1 ? "$_->[0]^$_->[1]" : $_->[0] } factor_exp("$term"))
  if $verbose;
