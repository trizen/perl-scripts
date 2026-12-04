#!/usr/bin/env perl

# Generalized from Daniel "Trizen" Șuteu's strong_psp_base2_smallest.pl
#
# Find the smallest strong pseudoprime to a base b >= 2 with exactly k >= 1
# distinct prime factors.
#
# Supports 32-bit Perl and 32-bit GMP without precalculating prime tables.
#
# Usage:
#   perl strong_psp_smallest.pl [options] base k
#
# Examples:
#   perl strong_psp_smallest.pl 2 1
#   perl strong_psp_smallest.pl 2 2
#   perl strong_psp_smallest.pl 2 3
#
# As a library:
#   my $n = smallest_strong_fermat_psp(2, $k, %opt);  # Math::GMPz (or undef if --max exceeded)
#
# Options:
#   --max=N           Optional upper bound on the search (default: unbounded)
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
# Requires Math::Prime::Util >= 0.74, Math::Prime::Util::GMP and Math::GMPz.
#
# Mathematical background
# -----------------------
# For a squarefree n = p_1 ... p_k let  z_p = ord_p(b)  and  t(p) = v_2(ord_p(b)).
# n is a strong pseudoprime to base b iff
#   (1) z_p | n - 1  for every p | n, and
#   (2) t(p) is the same for every p | n   (the "class" t of p).
# (Prime powers p^e, e >= 2, are only possible for Wieferich primes to base b.)

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz             qw(:mpz);
use Math::Prime::Util      qw(:all);
use Math::Prime::Util::GMP ();

use constant UV_MAX_32 => 4294967295;

sub _to_mpz ($x, $name) {
    return Rmpz_init_set($x)         if ref($x) eq 'Math::GMPz';
    die "$name must be an integer\n" if !defined($x) || "$x" !~ /\A[+-]?\d+\z/;
    return Rmpz_init_set_str("$x", 10);
}

# ---------------------------------------------------------------------------
# Smallest strong pseudoprime to $base_in with exactly $k distinct prime
# factors (returns a Math::GMPz object, or undef if none exists <= $opt{max}).
# ---------------------------------------------------------------------------

sub smallest_strong_fermat_psp ($base_in, $k, %opt) {

    my $BASE = _to_mpz($base_in, 'base');
    die "Base must be an integer >= 2\n" if Rmpz_cmp_ui($BASE, 2) < 0;

    die "k must be an integer >= 1\n" if !defined($k) || "$k" !~ /\A\d+\z/ || $k < 1;
    $k = 0 + $k;

    my $max_bound   = defined($opt{max}) ? _to_mpz($opt{max}, 'max') : undef;
    my $force_bits  = $opt{force_bits}  // 64;
    my $force_count = $opt{force_count} // 16;
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $verbose     = $opt{verbose}     // 0;

    die "force_bits must be a non-negative integer\n"  if $force_bits  !~ /\A\d+\z/;
    die "force_count must be a non-negative integer\n" if $force_count !~ /\A\d+\z/;
    die "force_ratio must be a non-negative number\n"  if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;

    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    return undef if defined($max_bound) && Rmpz_cmp_ui($max_bound, 9) < 0;

    # ---- state ----------------------------------------------------------------

    my $best;                           # smallest Math::GMPz solution found so far
    my $A_cur = Rmpz_init_set_ui(9);    # lower bound of the current search window
    my $B     = Rmpz_init();            # live upper bound (tightened to $best - 1 on hit)

    # @WIEF holds [$p, $emax, $Z_mpz, $t] for Wieferich primes to base b found so far.
    # $p is a native UV if <= UV_MAX_32, or a Math::GMPz object otherwise.
    my @WIEF;
    my $wief_have   = 2;        # all primes <= $wief_have have been checked for Wieferich property
    my $wief_have_z = undef;    # Math::GMPz cursor once $wief_have exceeds UV_MAX_32

    # Active class parameters: v_2(ord_p(b)) = t is tested as
    # b^(d_p * 2^ce) == cr (mod p), where d_p is the odd part of p-1.
    my ($ce, $cr) = (0, 1);

    my ($visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits) = (0) x 6;
    my ($g_runs, $walk_steps, $fermat_rejects, $filtered_primes) = (0) x 4;

    # Scratch values shared by all nodes
    my ($T, $T2, $T3, $F, $Q, $N1, $N, $R, $C1, $C2) = map { Rmpz_init() } 1 .. 10;
    my ($L2, $M2, $H, $LO, $TT, $NN, $S, $PE)        = map { Rmpz_init() } 1 .. 8;
    my ($X1, $X2, $X3, $X4, $GG)                     = map { Rmpz_init() } 1 .. 5;

    # ---- helpers --------------------------------------------------------------

    my sub record ($n) {
        return if Rmpz_cmp($n, $A_cur) < 0 || Rmpz_cmp($n, $B) > 0;
        if (!defined($best) || Rmpz_cmp($n, $best) < 0) {
            $best = Rmpz_init_set($n);
            Rmpz_sub_ui($B, $best, 1);
        }
    }

    my sub inv_mod ($rop, $a, $mod) {
        if (Rmpz_cmp_ui($mod, 1) == 0) {
            Rmpz_set_ui($rop, 1);
            return 1;
        }
        return Rmpz_invert($rop, $a, $mod);
    }

    my sub z_is_prime ($z) {
        return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : Rmpz_get_str($z, 10));
    }

    # v_2(ord_p(b)) == t for a native odd prime p (<= UV_MAX_32)
    my sub class_ok_uv ($p) {
        my $tv = valuation($p - 1, 2);
        return 0 if $tv <= $ce;
        my $bp = Rmpz_fdiv_ui($BASE, $p);
        return 0 if $bp == 0;
        my $x = powmod($bp, ($p - 1) >> ($tv - $ce), $p);
        return $cr == 1 ? ($x == 1) : ($x == $p - 1);
    }

    # v_2(ord_z(b)) == t for an mpz prime z
    my sub class_ok_z ($z) {
        Rmpz_sub_ui($C1, $z, 1);
        my $tv = Rmpz_scan1($C1, 0);
        return 0 if $tv <= $ce;
        Rmpz_fdiv_r($C2, $BASE, $z);
        return 0 if Rmpz_sgn($C2) == 0;
        Rmpz_sub_ui($C1, $z, 1);
        Rmpz_fdiv_q_2exp($C1, $C1, $tv - $ce);
        Rmpz_powm($C2, $BASE, $C1, $z);

        if ($cr == 1) {
            return Rmpz_cmp_ui($C2, 1) == 0;
        }
        Rmpz_add_ui($C2, $C2, 1);
        return Rmpz_cmp($C2, $z) == 0;
    }

    # Largest e >= 1 with b^z == 1 (mod p^e), where z = ord_p(b) (native UV p).
    my sub wieferich_exp_uv ($p, $z) {
        Rmpz_set_ui($PE, $p);
        my $e = 1;

        while (1) {
            Rmpz_mul_ui($PE, $PE, $p);
            Rmpz_powm_ui($R, $BASE, $z, $PE);
            return $e if Rmpz_cmp_ui($R, 1) != 0;
            ++$e;
        }
    }

    # Largest e >= 1 with b^z == 1 (mod p^e), where z = ord_p(b) (mpz prime p).
    my sub wieferich_exp_z ($p_z, $z_mpz) {
        Rmpz_set($PE, $p_z);
        my $e = 1;

        while (1) {
            Rmpz_mul($PE, $PE, $p_z);
            Rmpz_powm($R, $BASE, $z_mpz, $PE);
            return $e if Rmpz_cmp_ui($R, 1) != 0;
            ++$e;
        }
    }

    # Scan primes on demand up to $limit_z (using next_prime) for Wieferich primes to base b.
    # Only actual Wieferich primes (e >= 2) are stored in @WIEF; memory stays O(1).
    my sub extend_wieferich ($limit_z) {
        my $limit_uv = Rmpz_fits_ulong_p($limit_z) ? Rmpz_get_ui($limit_z) : undef;

        if (!defined $wief_have_z) {
            return if defined($limit_uv) && $limit_uv <= $wief_have;

            while (1) {
                my $np = next_prime($wief_have);
                if (!ref($np) && $np <= UV_MAX_32) {
                    last if defined($limit_uv) && $np > $limit_uv;
                    $wief_have = $np;

                    my $bp = Rmpz_fdiv_ui($BASE, $np);
                    next if $bp == 0;

                    my $is_wief = 0;
                    if ($np <= 65535) {
                        $is_wief = (powmod($bp, $np - 1, $np * $np) == 1) ? 1 : 0;
                    }
                    else {
                        Rmpz_ui_pow_ui($PE, $np, 2);
                        Rmpz_powm_ui($R, $BASE, $np - 1, $PE);
                        $is_wief = (Rmpz_cmp_ui($R, 1) == 0) ? 1 : 0;
                    }

                    if ($is_wief) {
                        my $zi    = znorder($bp, $np);
                        my $t     = valuation($zi, 2);
                        my $Z_mpz = Rmpz_init_set_ui($zi);
                        my $e     = wieferich_exp_uv($np, $zi);
                        push @WIEF, [$np, $e, $Z_mpz, $t] if $e > 1;
                    }
                }
                else {
                    last if defined($limit_uv);
                    $wief_have_z = Rmpz_init_set_str("$np", 10);
                    goto CHECK_WIEF_GMP;
                }
            }
            return;
        }

        while (1) {
            Rmpz_set_str($X1, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($wief_have_z, 10)), 10);
            last if Rmpz_cmp($X1, $limit_z) > 0;
            Rmpz_set($wief_have_z, $X1);

          CHECK_WIEF_GMP:
            last if Rmpz_cmp($wief_have_z, $limit_z) > 0;
            Rmpz_fdiv_r($R, $BASE, $wief_have_z);
            next if Rmpz_sgn($R) == 0;

            Rmpz_mul($PE, $wief_have_z, $wief_have_z);
            Rmpz_sub_ui($T, $wief_have_z, 1);
            Rmpz_powm($R, $BASE, $T, $PE);
            if (Rmpz_cmp_ui($R, 1) == 0) {
                my $zs    = Math::Prime::Util::GMP::znorder(Rmpz_get_str($BASE, 10), Rmpz_get_str($wief_have_z, 10));
                my $Z_mpz = Rmpz_init_set_str("$zs", 10);
                my $t     = Rmpz_scan1($Z_mpz, 0);
                my $e     = wieferich_exp_z($wief_have_z, $Z_mpz);
                push @WIEF, [Rmpz_init_set($wief_have_z), $e, $Z_mpz, $t] if $e > 1;
            }
        }
    }

    # ---- terminal prime ---------------------------------------------------------
    #
    # Candidates q = $start + j*$step <= $hi (all q == m^(-1) mod lcm(L, z_p)), for
    # the number n = $mult * q, where b^($mult - 1) == 1 (mod q) and q is a prime of
    # the active class not dividing $mbase. Since candidates are checked in increasing
    # order, the first valid hit is the smallest in this progression.

    my sub emit_terminal ($mult, $q_mpz) {
        Rmpz_mul($NN, $mult, $q_mpz);
        ++$terminal_hits;
        record($NN);
    }

    my sub scan_terminal ($mult, $start, $step, $hi, $mbase, $m_nontrivial) {

        Rmpz_sub($X2, $hi, $start);
        Rmpz_fdiv_q($X2, $X2, $step);    # number of steps - 1
        my $steps = Rmpz_fits_ulong_p($X2) ? Rmpz_get_ui($X2) + 1 : UV_MAX_32;

        Rmpz_sub_ui($X1, $mult, 1);      # D = mult - 1

        # ---- many candidates: q divides G = b^D - 1 (when small enough to factor) -----
        my $dbits = Rmpz_sizeinbase($X1, 2);
        if ($steps >= 16 && $dbits <= 22) {
            my $D = Rmpz_get_ui($X1);
            if ($steps > 8 + $D / 30 && $D * (Rmpz_sizeinbase($BASE, 2) - 1) <= 192) {
                Rmpz_pow_ui($GG, $BASE, $D);
                Rmpz_sub_ui($GG, $GG, 1);

                if (Rmpz_sizeinbase($GG, 2) <= 192) {
                    ++$g_runs;
                    return if Rmpz_cmp_ui($GG, 1) == 0;

                    my %seen;
                    my @factors = sort { length($a) <=> length($b) || $a cmp $b }
                      grep { !$seen{$_}++ } Math::Prime::Util::GMP::factor(Rmpz_get_str($GG, 10));

                    foreach my $qs (@factors) {
                        Rmpz_set_str($X3, "$qs", 10);
                        next if Rmpz_cmp($X3, $start) < 0;
                        last if Rmpz_cmp($X3, $hi) > 0;
                        Rmpz_sub($X4, $X3, $start);
                        next if !Rmpz_divisible_p($X4, $step);
                        next if $m_nontrivial && Rmpz_divisible_p($mbase, $X3);
                        next if !class_ok_z($X3);
                        emit_terminal($mult, $X3);
                        return;
                    }
                    return;
                }
            }
        }

        # ---- walk the arithmetic progression ---------------------------------------
        if (   Rmpz_fits_ulong_p($X1)
            && Rmpz_fits_ulong_p($hi)
            && Rmpz_fits_ulong_p($step)) {

            my ($tn, $hn, $sn, $en) = (Rmpz_get_ui($start), Rmpz_get_ui($hi), Rmpz_get_ui($step), Rmpz_get_ui($X1));

            for (; $tn <= $hn ; $tn += $sn) {
                ++$walk_steps;
                my $bp = Rmpz_fdiv_ui($BASE, $tn);
                next if $bp == 0 || powmod($bp, $en, $tn) != 1;
                next if !is_prime($tn);
                next if !class_ok_uv($tn);
                next if $m_nontrivial && Rmpz_divisible_ui_p($mbase, $tn);
                Rmpz_set_ui($X3, $tn);
                emit_terminal($mult, $X3);
                return;
            }
            return;
        }

        Rmpz_set($X3, $start);
        for (; Rmpz_cmp($X3, $hi) <= 0 ; Rmpz_add($X3, $X3, $step)) {
            ++$walk_steps;
            Rmpz_powm($R, $BASE, $X1, $X3);
            next if Rmpz_cmp_ui($R, 1) != 0;
            next if !z_is_prime($X3);
            next if $m_nontrivial && Rmpz_divisible_p($mbase, $X3);
            next if !class_ok_z($X3);
            emit_terminal($mult, $X3);
            return;
        }
    }

    # ---- search of all numbers n = mbase * q in [A_cur, B] inside class $t, where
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

            scan_terminal($mbase, $TT, $S, $qmax, $mbase, $m_nontrivial);
            return;
        }

        # c >= 2: generate primes of class $t strictly on demand via next_prime.
        # @P stores valid primes (native UV if <= UV_MAX_32, else Math::GMPz) and @Z their orders.
        my (@P, @Z);
        my $cur_p         = 2;
        my $cur_p_z       = undef;
        my $next_z        = Rmpz_init();
        my $exhausted     = 0;
        my $max_p_allowed = undef;

        my sub ensure_prime ($idx, $cap_uv = undef, $cap_z = undef) {
            return 1 if $idx <= $#P;
            return 0 if $exhausted;

            while ($#P < $idx) {
                if (!defined $cur_p_z) {
                    my $np = next_prime($cur_p);
                    if (!ref($np) && $np <= UV_MAX_32) {
                        return 0 if defined($cap_uv) && $np > $cap_uv;
                        if (defined $cap_z) {
                            Rmpz_set_ui($X1, $np);
                            if (Rmpz_cmp($X1, $cap_z) > 0) {
                                $exhausted = 1 if defined($max_p_allowed) && $cap_z == $max_p_allowed;
                                return 0;
                            }
                        }
                        $cur_p = $np;

                        next if !class_ok_uv($cur_p);
                        next
                          if $m_nontrivial
                          && (Rmpz_divisible_ui_p($mbase, $cur_p) || Rmpz_divisible_ui_p($L0, $cur_p));

                        my $bp    = Rmpz_fdiv_ui($BASE, $cur_p);
                        my $zi    = znorder($bp, $cur_p);
                        my $Z_mpz = Rmpz_init_set_ui($zi);

                        # n/p == 1 (mod z_p) and n/p > 1, so n >= p*(z_p + 1)
                        Rmpz_add_ui($X1, $Z_mpz, 1);
                        Rmpz_mul_ui($X1, $X1, $cur_p);
                        if (Rmpz_cmp($X1, $B) > 0) {
                            ++$filtered_primes;
                            next;
                        }

                        push @P, $cur_p;
                        push @Z, $Z_mpz;
                        next;
                    }
                    else {
                        return 0 if defined($cap_uv);
                        Rmpz_set_str($next_z, "$np", 10);
                        if (defined $cap_z && Rmpz_cmp($next_z, $cap_z) > 0) {
                            $exhausted = 1 if defined($max_p_allowed) && $cap_z == $max_p_allowed;
                            return 0;
                        }
                        $cur_p_z = Rmpz_init_set($next_z);
                        goto PROCESS_GMP_PRIME;
                    }
                }

                Rmpz_set_str($next_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($cur_p_z, 10)), 10);
                return 0 if defined($cap_uv);
                if (defined $cap_z && Rmpz_cmp($next_z, $cap_z) > 0) {
                    $exhausted = 1 if defined($max_p_allowed) && $cap_z == $max_p_allowed;
                    return 0;
                }
                Rmpz_set($cur_p_z, $next_z);

              PROCESS_GMP_PRIME:
                next if !class_ok_z($cur_p_z);
                next if $m_nontrivial && (Rmpz_divisible_p($mbase, $cur_p_z) || Rmpz_divisible_p($L0, $cur_p_z));

                my $zs    = Math::Prime::Util::GMP::znorder(Rmpz_get_str($BASE, 10), Rmpz_get_str($cur_p_z, 10));
                my $Z_mpz = Rmpz_init_set_str("$zs", 10);

                Rmpz_add_ui($X1, $Z_mpz, 1);
                Rmpz_mul($X1, $X1, $cur_p_z);
                if (Rmpz_cmp($X1, $B) > 0) {
                    ++$filtered_primes;
                    next;
                }

                push @P, Rmpz_init_set($cur_p_z);
                push @Z, $Z_mpz;
            }

            return 1;
        }

        # prefix[j] = mbase * (product of the j smallest allowed primes OF THE CLASS)
        my @prefix = (Rmpz_init_set($mbase));
        for my $j (1 .. $c) {
            Rmpz_fdiv_q($T, $B, $prefix[$j - 1]);
            my $ok =
                Rmpz_fits_ulong_p($T)
              ? ensure_prime($j - 1, Rmpz_get_ui($T), undef)
              : ensure_prime($j - 1, undef,           $T);
            return if !$ok;

            my $z  = Rmpz_init();
            my $pj = $P[$j - 1];
            if (!ref($pj)) {
                Rmpz_mul_ui($z, $prefix[$j - 1], $pj);
            }
            else {
                Rmpz_mul($z, $prefix[$j - 1], $pj);
            }
            return if Rmpz_cmp($z, $B) > 0;
            push @prefix, $z;
        }

        # The bound A matters only if it is above the smallest possible value.
        my $A         = Rmpz_init_set($A_floor);
        my $A_matters = (Rmpz_cmp($A, $prefix[$c]) > 0) ? 1 : 0;
        Rmpz_set($A, $prefix[$c]) if !$A_matters;

        # Largest prime that can appear in any non-terminal position
        $max_p_allowed = Rmpz_init_set_ui(3);
        for my $depth (0 .. $c - 2) {
            Rmpz_fdiv_q($T, $B, $prefix[$depth]);
            Rmpz_root($T, $T, $c - $depth);
            Rmpz_set($max_p_allowed, $T) if Rmpz_cmp($T, $max_p_allowed) > 0;
        }
        my $max_p_uv = Rmpz_fits_ulong_p($max_p_allowed) ? Rmpz_get_ui($max_p_allowed) : undef;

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

            # Bound of the loop over primes: p^rem <= qmax. lo > hi means dead node.
            Rmpz_root($T, $qmax, $rem);
            my $hi_z  = Rmpz_init_set($T);
            my $hi_uv = Rmpz_fits_ulong_p($hi_z) ? Rmpz_get_ui($hi_z) : undef;

            return if !ensure_prime($i0, $hi_uv, $hi_z);
            my $lo = $P[$i0];
            return if (!ref($lo) ? (defined($hi_uv) && $lo > $hi_uv) : (Rmpz_cmp($lo, $hi_z) > 0));

            # Lower bound for the cofactor: the product of the next primes of the class
            if (!ref($lo)) {
                Rmpz_set_ui($qmin, $lo);
            }
            else {
                Rmpz_set($qmin, $lo);
            }
            for my $offset (1 .. $rem - 1) {
                my $idx = $i0 + $offset;
                if (ensure_prime($idx, $max_p_uv, $max_p_allowed)) {
                    my $pk = $P[$idx];
                    if (!ref($pk)) {
                        Rmpz_mul_ui($qmin, $qmin, $pk);
                    }
                    else {
                        Rmpz_mul($qmin, $qmin, $pk);
                    }
                }
                else {
                    Rmpz_add_ui($T, $max_p_allowed, 1);
                    Rmpz_mul($qmin, $qmin, $T);
                }
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }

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

                if (Rmpz_fits_slong_p($T) && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {

                    my $cnt = Rmpz_get_ui($T) + 1;

                    # Cost model: factoring one candidate costs about as much as visiting
                    # one prime of the ordinary loop; estimate how many primes that is.
                    my $thr = $force_count;
                    if ($force_ratio > 0) {
                        my $lo_val = !ref($lo)       ? $lo    : Rmpz_get_d($lo);
                        my $hi_val = defined($hi_uv) ? $hi_uv : Rmpz_get_d($hi_z);
                        my $N_est =
                          $hi_val > $lo_val
                          ? ($hi_val / log($hi_val) - $lo_val / log($lo_val > 2 ? $lo_val : 3))
                          : 1;
                        $N_est = 1 if $N_est < 1;
                        my $by_cost = $force_ratio * $N_est;
                        $thr = $by_cost if $by_cost > $thr;
                    }

                    if ($cnt <= $thr) {

                        ++$forced_nodes;
                        Rmpz_set($Q, $F);
                        my $lo_str = !ref($lo) ? $lo : Rmpz_get_str($lo, 10);

                        while (Rmpz_cmp($Q, $qmax) <= 0) {
                            ++$factorizations;

                            my $qs = Rmpz_fits_ulong_p($Q) ? Rmpz_get_ui($Q) : Rmpz_get_str($Q, 10);

                            if (is_rough($qs, $lo_str)) {

                                my $pass = 1;

                                if ($rem > 1) {

                                    # n = m*Q must be a Fermat pseudoprime to base b:
                                    # one modular exponentiation instead of factoring Q
                                    Rmpz_mul($N, $m, $Q);
                                    Rmpz_sub_ui($N1, $N, 1);
                                    Rmpz_powm($R, $BASE, $N1, $N);
                                    if (Rmpz_cmp_ui($R, 1) != 0) { $pass = 0; ++$fermat_rejects }
                                    $pass = 0 if $pass && !is_almost_prime($rem, $qs);
                                }
                                else {
                                    $pass = 0 if !is_prime($qs);
                                }

                                if ($pass) {
                                    my @f = ($rem == 1) ? ([$qs, 1]) : factor_exp($qs);
                                    if (@f == $rem && $f[0][0] >= $lo_str) {
                                        my $ok = 1;
                                        Rmpz_mul($N, $m, $Q);
                                        Rmpz_sub_ui($N1, $N, 1);
                                        for my $pe (@f) {
                                            my ($s, $e) = @$pe;
                                            if ($e != 1) { $ok = 0; last }
                                            Rmpz_set_str($T3, "$s", 10);
                                            if ($m_nontrivial && Rmpz_divisible_p($mbase, $T3)) { $ok = 0; last }
                                            if (!class_ok_z($T3))                               { $ok = 0; last }
                                            Rmpz_powm($R, $BASE, $N1, $T3);
                                            if (Rmpz_cmp_ui($R, 1) != 0) { $ok = 0; last }
                                        }
                                        if ($ok) {
                                            record($N);
                                            return;    # $Q is strictly increasing, so this is the smallest
                                        }
                                    }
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

                for (my $i = $i0 ; ; ++$i) {
                    last if !ensure_prime($i, $hi_uv, $hi_z);
                    my $p = $P[$i];
                    last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_z) > 0));
                    my $z_mpz = $Z[$i];

                    # z_p must be coprime to m (a prime of m cannot divide both n and n-1)
                    Rmpz_gcd($T, $m, $z_mpz);
                    next if Rmpz_cmp_ui($T, 1) != 0;

                    Rmpz_lcm($child_lcm, $L, $z_mpz);

                    # L divides n-1, hence L < n <= B
                    next if Rmpz_cmp($child_lcm, $B) >= 0;

                    if (!ref($p)) {
                        Rmpz_mul_ui($child_m, $m, $p);
                    }
                    else {
                        Rmpz_mul($child_m, $m, $p);
                    }
                    __SUB__->($d + 1, $i + 1, $rem - 1);

                    if (defined $best) {
                        Rmpz_fdiv_q($qmax, $B, $m);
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

            # ---- tail: two primes left, p and the terminal prime q --------------------
            #
            # For m2 = m*p and L2 = lcm(L, z_p):
            #   q == m2^(-1) (mod L2),   b^(m2-1) == 1 (mod q),
            #   p < q <= floor(qmax / p), and q belongs to the class
            ++$tail_nodes;

            my $i;
            for ($i = $i0 ; ; ++$i) {
                last if !ensure_prime($i, $hi_uv, $hi_z);
                my $p = $P[$i];
                last if (!ref($p) ? (defined($hi_uv) && $p > $hi_uv) : (Rmpz_cmp($p, $hi_z) > 0));

                Rmpz_lcm($L2, $L, $Z[$i]);
                if (!ref($p)) {
                    Rmpz_mul_ui($M2, $m, $p);
                }
                else {
                    Rmpz_mul($M2, $m, $p);
                }

                # m2 has no inverse modulo L2 exactly when gcd(m, z_p) != 1: such primes are
                # rejected here, so no separate gcd test is needed in this loop.
                inv_mod($TT, $M2, $L2) or next;

                # common case: the residue is above the window -> no terminal prime
                if (!ref($p)) {
                    Rmpz_fdiv_q_ui($H, $qmax, $p);
                }
                else {
                    Rmpz_fdiv_q($H, $qmax, $p);
                }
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

                if (!ref($p)) {
                    Rmpz_set_ui($LO, $p);
                    Rmpz_add_ui($LO, $LO, 2);
                }
                else {
                    Rmpz_add_ui($LO, $p, 2);
                }

                if ($A_matters) {
                    if (!ref($p)) {
                        Rmpz_cdiv_q_ui($T2, $aq, $p);
                    }
                    else {
                        Rmpz_cdiv_q($T2, $aq, $p);
                    }
                    Rmpz_set($LO, $T2) if Rmpz_cmp($T2, $LO) > 0;
                }

                if (Rmpz_cmp($TT, $LO) < 0) {
                    Rmpz_sub($T2, $LO, $TT);
                    Rmpz_cdiv_q($T2, $T2, $S);
                    Rmpz_addmul($TT, $T2, $S);
                }
                next if Rmpz_cmp($TT, $H) > 0;

                scan_terminal($M2, $TT, $S, $H, $mbase, $m_nontrivial);

                if (defined $best) {
                    Rmpz_fdiv_q($qmax, $B, $m);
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

        # numbers divisible by w^e (e >= 2) for Wieferich primes w of this class
        my @combos = ([$one, $one, 0]);

        foreach my $w (@WIEF) {
            my ($p, $emax, $z_mpz, $wt) = @$w;
            next if $wt != $t;
            my @new;
            foreach my $cb (@combos) {
                my ($m0, $l0, $r) = @$cb;
                next if $r + 1 > $k;
                for my $e (2 .. $emax) {
                    my $nm = Rmpz_init();
                    if (!ref($p)) {
                        Rmpz_ui_pow_ui($nm, $p, $e);
                    }
                    else {
                        Rmpz_pow_ui($nm, $p, $e);
                    }
                    Rmpz_mul($nm, $nm, $m0);
                    last if Rmpz_cmp($nm, $B) > 0;
                    my $nl = Rmpz_init();
                    Rmpz_lcm($nl, $z_mpz, $l0);
                    push @new, [$nm, $nl, $r + 1];
                }
            }
            push @combos, @new;
        }

        shift @combos;    # the squarefree run is done

        foreach my $cb (@combos) {
            search_combo($t, $A, @$cb);
        }
    }

    # ---- main ---------------------------------------------------------------------------

    my $started = time();

    if ($k == 1) {

        # Smallest n = p^2 with b^(p-1) == 1 (mod p^2) (smallest Wieferich prime to base b)
        my $max_p_z;
        my $max_p_uv;
        if (defined $max_bound) {
            $max_p_z = Rmpz_init();
            Rmpz_sqrt($max_p_z, $max_bound);
            $max_p_uv = Rmpz_fits_ulong_p($max_p_z) ? Rmpz_get_ui($max_p_z) : undef;
        }

        my $p   = 2;
        my $p_z = undef;

        while (1) {
            if (!defined $p_z) {
                my $np = next_prime($p);
                if (!ref($np) && $np <= UV_MAX_32) {
                    last if defined($max_p_uv) && $np > $max_p_uv;
                    $p = $np;

                    my $bp = Rmpz_fdiv_ui($BASE, $p);
                    next if $bp == 0;

                    if ($p <= 65535) {
                        if (powmod($bp, $p - 1, $p * $p) == 1) {
                            $best = Rmpz_init();
                            Rmpz_ui_pow_ui($best, $p, 2);
                            last;
                        }
                    }
                    else {
                        Rmpz_ui_pow_ui($PE, $p, 2);
                        Rmpz_powm_ui($R, $BASE, $p - 1, $PE);
                        if (Rmpz_cmp_ui($R, 1) == 0) {
                            $best = Rmpz_init_set($PE);
                            last;
                        }
                    }
                }
                else {
                    last if defined($max_p_uv);
                    $p_z = Rmpz_init_set_str("$np", 10);
                    goto CHECK_K1_GMP;
                }
            }
            else {
                Rmpz_set_str($p_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_z, 10)), 10);

              CHECK_K1_GMP:
                last if defined($max_p_z) && Rmpz_cmp($p_z, $max_p_z) > 0;
                Rmpz_fdiv_r($R, $BASE, $p_z);
                next if Rmpz_sgn($R) == 0;

                Rmpz_mul($PE, $p_z, $p_z);
                Rmpz_sub_ui($T, $p_z, 1);
                Rmpz_powm($R, $BASE, $T, $PE);
                if (Rmpz_cmp_ui($R, 1) == 0) {
                    $best = Rmpz_init_set($PE);
                    last;
                }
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
                my $z = Rmpz_init();
                while (1) {
                    if (!defined $p_z) {
                        my $np = next_prime($p);
                        if (!ref($np) && $np <= UV_MAX_32) {
                            $p = $np;
                            next if Rmpz_divisible_ui_p($BASE, $p);
                            Rmpz_mul_ui($z, $prefix0[$j - 1], $p);
                            last;
                        }
                        else {
                            $p_z = Rmpz_init_set_str("$np", 10);
                            next if Rmpz_divisible_p($BASE, $p_z);
                            Rmpz_mul($z, $prefix0[$j - 1], $p_z);
                            last;
                        }
                    }
                    else {
                        Rmpz_set_str($p_z, Math::Prime::Util::GMP::next_prime(Rmpz_get_str($p_z, 10)), 10);
                        next if Rmpz_divisible_p($BASE, $p_z);
                        Rmpz_mul($z, $prefix0[$j - 1], $p_z);
                        last;
                    }
                }
                return undef if defined($max_bound) && Rmpz_cmp($z, $max_bound) > 0;
                push @prefix0, $z;
            }
        }

        Rmpz_set($A_cur, $prefix0[$k]) if Rmpz_cmp($A_cur, $prefix0[$k]) < 0;

        # Grow the search ceiling geometrically until the first solution is found,
        # then finish checking the current window with $B tightened to $best - 1.
        my $B_cur = Rmpz_init_set($A_cur);
        Rmpz_mul_ui($B_cur, $B_cur, 64);
        Rmpz_set_ui($B_cur, 10_000) if Rmpz_cmp_ui($B_cur, 10_000) < 0;

        my $wief_limit = Rmpz_init();

        while (!defined $best) {
            if (defined $max_bound) {
                last                         if Rmpz_cmp($A_cur, $max_bound) > 0;
                Rmpz_set($B_cur, $max_bound) if Rmpz_cmp($B_cur, $max_bound) > 0;
            }

            Rmpz_set($B, $B_cur);

            # Any Wieferich factor w^e (e >= 2) has w^2 * prefix0[k - 1] <= B
            Rmpz_fdiv_q($wief_limit, $B, $prefix0[$k - 1]);
            Rmpz_sqrt($wief_limit, $wief_limit);
            extend_wieferich($wief_limit);

            my $max_bits = Rmpz_sizeinbase($B, 2);
            for (my $t = 0 ; $t * $k < $max_bits ; ++$t) {
                $ce = $t == 0 ? 0 : $t - 1;
                $cr = $t == 0 ? 1 : -1;

                search_class($t, $A_cur);
            }

            last if defined $best;
            last if defined($max_bound) && Rmpz_cmp($B_cur, $max_bound) >= 0;

            Rmpz_add_ui($A_cur, $B_cur, 1);
            Rmpz_mul_ui($B_cur, $B_cur, 8);
        }
    }

    if ($verbose) {
        printf STDERR
"base=%s k=%d smallest=%s nodes=%d tails=%d tail_primes=%d forced=%d factorizations=%d fermat_rejects=%d g_runs=%d walk_steps=%d filtered_primes=%d terminal=%d time=%.3f s\n",
          Rmpz_get_str($BASE, 10), $k, defined($best) ? Rmpz_get_str($best, 10) : 'none',
          $visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $fermat_rejects,
          $g_runs, $walk_steps, $filtered_primes, $terminal_hits, time() - $started;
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
  perl strong_psp_smallest.pl [options] base k

Find the smallest strong pseudoprime to base >= 2 with exactly k >= 1
distinct prime factors.

Examples:
  perl strong_psp_smallest.pl 2 1
  perl strong_psp_smallest.pl 2 2
  perl strong_psp_smallest.pl 2 3

Options:
  --max=N           Optional upper bound on the search (default: unbounded)
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when at most N candidates remain (16)
  --force-ratio=X   Also factor directly when candidates <= X * estimated loop
                    size (0.75; 0 = use only --force-count)
  --verbose         Print search statistics and factorization to STDERR
  --help            Show this help
USAGE
    exit $status;
}

my $max_arg;
my $force_bits  = 64;
my $force_count = 16;
my $force_ratio = 0.75;
my $verbose     = 0;
my $help        = 0;

GetOptions(
           'max=s'         => \$max_arg,
           'force-bits=i'  => \$force_bits,
           'force-count=i' => \$force_count,
           'force-ratio=f' => \$force_ratio,
           'verbose!'      => \$verbose,
           'help|h'        => \$help,
          )
  or usage(2);

usage(0) if $help;
usage(2) if @ARGV != 2;

my ($base, $k) = @ARGV;

my $term = smallest_strong_fermat_psp(
                                      $base, $k,
                                      max         => $max_arg,
                                      force_bits  => $force_bits,
                                      force_count => $force_count,
                                      force_ratio => $force_ratio,
                                      verbose     => $verbose,
                                     );

if (defined $term) {
    say $term;
    say STDERR "  $term = ", join(' * ', map { $_->[1] > 1 ? "$_->[0]^$_->[1]" : $_->[0] } factor_exp("$term"))
      if $verbose;
}
