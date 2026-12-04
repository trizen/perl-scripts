#!/usr/bin/env perl

# Generalized from Daniel "Trizen" Șuteu's strong_psp_base2_smallest.pl
#
# Generate all strong pseudoprimes simultaneously to multiple bases b_1, ..., b_m >= 2
# with exactly k >= 1 distinct prime factors in a given range [A, B].
#
# Assumes 32-bit Perl and 32-bit GMP.
#
# Usage:
#   perl strong_psp_range.pl [options] bases k A B
#
# Examples:
#   perl strong_psp_range.pl 2,3 2 1 10000000
#   perl strong_psp_range.pl 2,3 3 1 5000000000
#
# As a library:
#   my $list = strong_fermat_psp_range([2, 3], $k, $A, $B, %opt);  # arrayref of Math::GMPz
#
# Options:
#   --force-bits=N    Factor cofactors only when q_max has at most N bits
#                     (default: 64; 0 disables forced completion)
#   --force-count=N   Always factor directly when at most N candidates remain
#                     (default: 16; 0 disables forced completion)
#   --force-ratio=X   Also factor directly whenever the number of candidates is
#                     at most X * (estimated number of primes the ordinary loop
#                     would visit) (default: 0.75; 0 = use only --force-count)
#   --verbose         Print search statistics and factorizations to STDERR
#   --help            Show this help
#
# Requires Math::Prime::Util >= 0.74, Math::Prime::Util::GMP and Math::GMPz.
#
# Mathematical background
# -----------------------
# For a squarefree n = p_1 ... p_k let  z_p = lcm_i ord_p(b_i)  and  t_i(p) = v_2(ord_p(b_i)).
# n is a strong pseudoprime to all the bases iff
#   (1) z_p | n - 1  for every p | n, and
#   (2) the vector (t_1(p), ..., t_m(p)) is the same for every p | n   (the "class" of p).
# (Prime powers p^e, e >= 2, are only possible for simultaneous Wieferich primes.)
#
# What the multiple bases are used for (compared with a single base)
# ------------------------------------------------------------------
#   * Redundant bases are dropped: a strong pseudoprime to c is a strong pseudoprime to c^j
#     for every j >= 1, so a base that is a perfect power of another base adds nothing.
#   * The classes (t_1, ..., t_m) split the primes into disjoint lists, and the search is done
#     inside one class at a time; the minimal product of k primes is taken from the class list
#     (not from all the primes), which discards most classes and shrinks the sieve limit.
#   * For every prime p | n:  n/p == 1 (mod z_p), hence n >= p*(z_p + 1).  With several bases z_p
#     is the lcm of several orders, so this removes all the primes p with p*(z_p + 1) > B from
#     the tables (they could never divide a number <= B).
#   * Terminal prime q:  q | b_i^(m-1) - 1  for every i, i.e.  q | G = gcd_i(b_i^(m-1) - 1).  With
#     two or more bases G is tiny, so when the arithmetic progression of candidates for q is long,
#     the prime factors of G are tested instead of walking the whole progression.
#   * Candidates are tested with the cheapest test first: the Fermat test to each base
#     (native powmod when q fits in 31 bits), then primality, then the class.

use v5.36;
use strict;
use warnings;
no warnings 'recursion';

use Getopt::Long qw(GetOptions);
use List::Util   qw(max);
use Time::HiRes  qw(time);

use Math::GMPz             qw(:mpz);
use Math::Prime::Util      qw(:all);
use Math::Prime::Util::GMP ();

sub _to_mpz ($x, $name) {
    return Rmpz_init_set($x)         if ref($x) eq 'Math::GMPz';
    die "$name must be an integer\n" if !defined($x) || "$x" !~ /\A[+-]?\d+\z/;
    return Rmpz_init_set_str("$x", 10);
}

# ---------------------------------------------------------------------------
# All strong pseudoprimes to all bases in $bases_in with exactly $k distinct
# prime factors in [$A_in, $B_in].
# ---------------------------------------------------------------------------

sub strong_fermat_psp_range ($bases_in, $k, $A_in, $B_in, %opt) {

    my @raw_bases = ref($bases_in) eq 'ARRAY' ? @$bases_in : split(/\s*,\s*/, $bases_in // '');
    die "At least one base >= 2 must be provided\n" if !@raw_bases;

    my (@BASES, %seen_base);
    for my $b_raw (@raw_bases) {
        my $bz = _to_mpz($b_raw, 'base');
        die "Each base must be an integer >= 2\n" if Rmpz_cmp_ui($bz, 2) < 0;
        my $bstr = Rmpz_get_str($bz, 10);
        next if $seen_base{$bstr}++;
        push @BASES, $bz;
    }

    # A strong pseudoprime to c is a strong pseudoprime to c^j (j >= 1), so a base that is a
    # perfect power of a smaller base is redundant.
    {
        my @sorted = sort { Rmpz_cmp($a, $b) } @BASES;
        my @keep;
        for my $b (@sorted) {
            my $redundant = 0;
            for my $c (@keep) {
                my $x = Rmpz_init_set($c);
                Rmpz_mul($x, $x, $c) while Rmpz_cmp($x, $b) < 0;
                if (Rmpz_cmp($x, $b) == 0) { $redundant = 1; last }
            }
            push @keep, $b if !$redundant;
        }
        @BASES = @keep;
    }

    die "k must be an integer >= 1\n" if !defined($k) || "$k" !~ /\A\d+\z/ || $k < 1;
    $k = 0 + $k;

    my $A_orig = _to_mpz($A_in, 'A');
    my $B      = _to_mpz($B_in, 'B');

    my $force_bits  = $opt{force_bits}  // 64;
    my $force_count = $opt{force_count} // 16;
    my $force_ratio = $opt{force_ratio} // 0.75;
    my $verbose     = $opt{verbose}     // 0;

    die "force_bits must be a non-negative integer\n"  if $force_bits  !~ /\A\d+\z/;
    die "force_count must be a non-negative integer\n" if $force_count !~ /\A\d+\z/;
    die "force_ratio must be a non-negative number\n"  if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;

    my $force_ok = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    # Strong pseudoprimes are odd composites >= 9.
    Rmpz_set_ui($A_orig, 9) if Rmpz_cmp_ui($A_orig, 9) < 0;
    return []               if Rmpz_cmp($A_orig, $B) > 0;

    my $nbases = scalar(@BASES);

    # ---- state ----------------------------------------------------------------

    my @found;

    # Odd primes p (with p !| b_i) and combined orders Z_p = lcm_i(ord_p(b_i)) grouped by class
    # key "t_1,...,t_m" where t_i = v_2(ord_p(b_i)).
    #   %CP   key -> [primes]            (only primes with p*(Z_p+1) <= B)
    #   %CZ   key -> [Z_p as Math::GMPz]
    #   %CT   key -> [t_1 .. t_m],   %CMAX key -> max(t)
    # @WIEF holds [$p, $emax, $Z_mpz, $key] for simultaneous Wieferich primes.
    my (%CP, %CZ, %CT, %CMAX, @WIEF);
    my $have = 2;    # all primes <= $have have been examined

    # Active class parameters: for each base i, v_2(ord_p(b_i)) = t_i is tested as
    # b_i^(d_p * 2^ce_i) == cr_i (mod p), where d_p is the odd part of p-1.
    my (@ce, @cr);
    my $ce_max = 0;

    my ($visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $terminal_hits) = (0) x 6;
    my ($g_runs, $walk_steps, $fermat_rejects, $filtered_primes) = (0) x 4;

    # Scratch values shared by all nodes
    my ($T, $T2, $T3, $F, $Q, $N1, $N, $R, $C1, $C2) = map { Rmpz_init() } 1 .. 10;
    my ($L2, $M2, $H, $LO, $TT, $NN, $S, $PE)        = map { Rmpz_init() } 1 .. 8;
    my ($X1, $X2, $X3, $X4, $GG)                     = map { Rmpz_init() } 1 .. 5;

    # ---- helpers --------------------------------------------------------------

    my sub record ($n) {
        return if Rmpz_cmp($n, $A_orig) < 0 || Rmpz_cmp($n, $B) > 0;
        push @found, Rmpz_init_set($n);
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

    my sub divides_any_base_ui ($u) {
        for my $B_BASE (@BASES) {
            return 1 if Rmpz_divisible_ui_p($B_BASE, $u);
        }
        return 0;
    }

    # v_2(ord_p(b_i)) == t_i for all bases b_i, for a native odd prime p (< 2^32)
    my sub class_ok_uv ($p) {
        my $tv = valuation($p - 1, 2);
        return 0 if $tv <= $ce_max;
        for my $i (0 .. $#BASES) {
            my $bp = Rmpz_fdiv_ui($BASES[$i], $p);
            return 0 if $bp == 0;
            my $x = powmod($bp, ($p - 1) >> ($tv - $ce[$i]), $p);
            if ($cr[$i] == 1) {
                return 0 if $x != 1;
            }
            else {
                return 0 if $x != $p - 1;
            }
        }
        return 1;
    }

    # v_2(ord_z(b_i)) == t_i for all bases b_i, for an mpz prime z
    my sub class_ok_z ($z) {
        Rmpz_sub_ui($C1, $z, 1);
        my $tv = Rmpz_scan1($C1, 0);
        return 0 if $tv <= $ce_max;
        for my $i (0 .. $#BASES) {
            Rmpz_fdiv_r($C2, $BASES[$i], $z);
            return 0 if Rmpz_sgn($C2) == 0;
            Rmpz_sub_ui($C1, $z, 1);
            Rmpz_fdiv_q_2exp($C1, $C1, $tv - $ce[$i]);
            Rmpz_powm($C2, $BASES[$i], $C1, $z);
            if ($cr[$i] == 1) {
                return 0 if Rmpz_cmp_ui($C2, 1) != 0;
            }
            else {
                Rmpz_add_ui($C2, $C2, 1);
                return 0 if Rmpz_cmp($C2, $z) != 0;
            }
        }
        return 1;
    }

    # Largest e >= 1 with b_i^(z_i) == 1 (mod p^e) for all bases b_i, where z_i = ord_p(b_i).
    my sub wieferich_exp ($p, $z_list) {
        Rmpz_set_ui($PE, $p);
        my $e = 1;

        while (1) {
            Rmpz_mul_ui($PE, $PE, $p);
            for my $i (0 .. $#$z_list) {
                Rmpz_powm_ui($R, $BASES[$i], $z_list->[$i], $PE);
                return $e if Rmpz_cmp_ui($R, 1) != 0;
            }
            ++$e;
        }
    }

    # For k = 1 only: the simultaneous Wieferich primes p <= $limit (n = p^e, e >= 2).
    my sub wieferich_scan ($limit) {
      PRIMES: foreach my $p (@{primes(3, $limit)}) {
            my @z_list;
            for my $B_BASE (@BASES) {
                my $bp = Rmpz_fdiv_ui($B_BASE, $p);
                next PRIMES if $bp == 0;
                push @z_list, znorder($bp, $p);
            }
            my $e = wieferich_exp($p, \@z_list);
            push @WIEF, [$p, $e, undef, ''] if $e > 1;
        }
    }

    # Examine the primes in ($have, $limit] (k >= 2): orders, classes and Wieferich primes.
    my sub extend_primes ($limit) {
        return if $limit <= $have;

      PRIMES: foreach my $p (@{primes($have + 1, $limit)}) {
            my (@z_list, @t_list);
            my $Z_mpz = Rmpz_init_set_ui(1);

            for my $B_BASE (@BASES) {
                my $bp = Rmpz_fdiv_ui($B_BASE, $p);
                next PRIMES if $bp == 0;    # p divides b_i, so gcd(n, b_i) != 1
                my $zi = znorder($bp, $p);
                push @z_list, $zi;
                push @t_list, valuation($zi, 2);
                Rmpz_lcm_ui($Z_mpz, $Z_mpz, $zi);
            }

            # n/p == 1 (mod z_p) and n/p > 1, so n >= p*(z_p + 1)
            Rmpz_add_ui($X1, $Z_mpz, 1);
            Rmpz_mul_ui($X1, $X1, $p);
            if (Rmpz_cmp($X1, $B) > 0) { ++$filtered_primes; next PRIMES }

            my $key = join(',', @t_list);
            if (!exists $CT{$key}) {
                $CT{$key}   = \@t_list;
                $CMAX{$key} = max(@t_list);
            }

            push @{$CP{$key}}, $p;
            push @{$CZ{$key}}, $Z_mpz;

            my $e = wieferich_exp($p, \@z_list);
            push @WIEF, [$p, $e, $Z_mpz, $key] if $e > 1;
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

        die "Range too large\n" if !Rmpz_fits_ulong_p($limit);

        my $s = Rmpz_get_ui($limit);
        extend_primes($s);
        return $s;
    }

    # ---- terminal prime ---------------------------------------------------------
    #
    # Candidates q = $start + j*$step <= $hi (all q that are == m^(-1) mod lcm(L, z_p)), for
    # the number n = $mult * q, where  b_i^($mult - 1) == 1 (mod q)  for all i  and q is a
    # prime of the active class not dividing $mbase.

    my sub emit_terminal ($mult, $q_mpz) {
        Rmpz_mul($NN, $mult, $q_mpz);
        ++$terminal_hits;
        record($NN);
    }

    my sub scan_terminal ($mult, $start, $step, $hi, $mbase, $m_nontrivial) {

        Rmpz_sub($X2, $hi, $start);
        Rmpz_fdiv_q($X2, $X2, $step);    # number of steps - 1
        my $steps = Rmpz_fits_ulong_p($X2) ? Rmpz_get_ui($X2) + 1 : 4294967295;

        Rmpz_sub_ui($X1, $mult, 1);      # D = mult - 1

        # ---- many candidates: q divides G = gcd_i(b_i^D - 1) --------------------------
        my $dbits = Rmpz_sizeinbase($X1, 2);
        if ($steps >= 16 && $dbits <= 22) {
            my $D = Rmpz_get_ui($X1);
            if ($steps > 8 + $D / 30) {

                # G is small for two or more bases; for a single base it is b^D - 1
                my $ok = 1;
                if ($nbases == 1 && $D * (Rmpz_sizeinbase($BASES[0], 2) - 1) > 200) { $ok = 0 }

                if ($ok) {
                    Rmpz_pow_ui($GG, $BASES[0], $D);
                    Rmpz_sub_ui($GG, $GG, 1);
                    for my $i (1 .. $#BASES) {
                        last if Rmpz_cmp_ui($GG, 1) == 0;
                        Rmpz_pow_ui($X3, $BASES[$i], $D);
                        Rmpz_sub_ui($X3, $X3, 1);
                        Rmpz_gcd($GG, $GG, $X3);
                    }

                    if (Rmpz_sizeinbase($GG, 2) <= 192) {
                        ++$g_runs;
                        return if Rmpz_cmp_ui($GG, 1) == 0;

                        my %seen;
                        foreach my $qs (Math::Prime::Util::GMP::factor(Rmpz_get_str($GG, 10))) {
                            next if $seen{$qs}++;
                            Rmpz_set_str($X3, "$qs", 10);
                            next if Rmpz_cmp($X3, $start) < 0;
                            next if Rmpz_cmp($X3, $hi) > 0;
                            Rmpz_sub($X4, $X3, $start);
                            next if !Rmpz_divisible_p($X4, $step);
                            next if $m_nontrivial && Rmpz_divisible_p($mbase, $X3);
                            next if !class_ok_z($X3);
                            emit_terminal($mult, $X3);
                        }
                        return;
                    }
                }
            }
        }

        # ---- walk the arithmetic progression ---------------------------------------
        if (   Rmpz_fits_ulong_p($X1)
            && Rmpz_fits_ulong_p($hi)
            && Rmpz_fits_ulong_p($step)) {

            my ($tn, $hn, $sn, $en) = (Rmpz_get_ui($start), Rmpz_get_ui($hi), Rmpz_get_ui($step), Rmpz_get_ui($X1));

          CAND: for (; $tn <= $hn ; $tn += $sn) {
                ++$walk_steps;
                for my $B_BASE (@BASES) {
                    my $bp = Rmpz_fdiv_ui($B_BASE, $tn);
                    next CAND if $bp == 0 || powmod($bp, $en, $tn) != 1;
                }
                next if !is_prime($tn);
                next if !class_ok_uv($tn);
                next if $m_nontrivial && Rmpz_divisible_ui_p($mbase, $tn);
                Rmpz_set_ui($X3, $tn);
                emit_terminal($mult, $X3);
            }
            return;
        }

        Rmpz_set($X3, $start);
        for (; Rmpz_cmp($X3, $hi) <= 0 ; Rmpz_add($X3, $X3, $step)) {
            ++$walk_steps;
            my $good = 1;
            for my $B_BASE (@BASES) {
                Rmpz_powm($R, $B_BASE, $X1, $X3);
                if (Rmpz_cmp_ui($R, 1) != 0) { $good = 0; last }
            }
            next if !$good;
            next if !z_is_prime($X3);
            next if $m_nontrivial && Rmpz_divisible_p($mbase, $X3);
            next if !class_ok_z($X3);
            emit_terminal($mult, $X3);
        }
    }

    # ---- search of all numbers n = mbase * q in [A, B] inside class $key, where
    # mbase = prod w^e (Wieferich powers, r distinct primes) and q is a squarefree product
    # of c = k - r primes of the class that do not divide mbase.

    my sub search_combo ($key, $A_floor, $mbase, $L0, $r) {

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

        # c == 1: n = mbase * q for a single terminal prime q in class $key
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

        # c >= 2: prefix[j] = mbase * (product of the j smallest allowed primes OF THE CLASS)
        my @prefix = (Rmpz_init_set($mbase));
        {
            my $cl  = $CP{$key} // [];
            my $idx = 0;
            for my $j (1 .. $c) {
                my $p0;
                while ($idx < @$cl) {
                    my $cand = $cl->[$idx++];
                    next if Rmpz_divisible_ui_p($mbase, $cand) || Rmpz_divisible_ui_p($L0, $cand);
                    $p0 = $cand;
                    last;
                }

                # primes of the class that are not in the table are > $have
                $p0 //= $have + 1;

                my $z = Rmpz_init();
                Rmpz_mul_ui($z, $prefix[$j - 1], $p0);
                return if Rmpz_cmp($z, $B) > 0;
                push @prefix, $z;
            }
        }

        # The bound A matters only if it is above the smallest possible value.
        my $A         = Rmpz_init_set($A_floor);
        my $A_matters = (Rmpz_cmp($A, $prefix[$c]) > 0) ? 1 : 0;
        Rmpz_set($A, $prefix[$c]) if !$A_matters;

        my $sieve_max = sieve_for(\@prefix, $c);

        # Allowed primes of the class (and their combined orders); the last element is a
        # sentinel larger than every loop bound (and a lower bound for every unlisted prime).
        my (@P, @Z);
        {
            my $cp = $CP{$key} // [];
            my $cz = $CZ{$key} // [];
            for my $i (0 .. $#$cp) {
                my $p = $cp->[$i];
                last if $p > $sieve_max;
                next if $m_nontrivial && (Rmpz_divisible_ui_p($mbase, $p) || Rmpz_divisible_ui_p($L0, $p));
                push @P, $p;
                push @Z, $cz->[$i];
            }
            push @P, $sieve_max + 1;
            push @Z, Rmpz_init_set_ui(1);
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
            my $hi = Rmpz_get_ui($T);    # fits: qmax^(1/rem) <= sieve limit
            return if $lo > $hi;

            # Lower bound for the cofactor: the product of the next primes of the class
            Rmpz_set_ui($qmin, $lo);
            Rmpz_mul_ui($qmin, $qmin, $P[$i0 + $_ > $#P ? $#P : $i0 + $_]) for 1 .. $rem - 1;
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

                if (Rmpz_fits_slong_p($T) && Rmpz_sizeinbase($qmax, 2) <= $force_bits) {

                    my $cnt = Rmpz_get_ui($T) + 1;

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

                            my $qs = Rmpz_fits_ulong_p($Q) ? Rmpz_get_ui($Q) : Rmpz_get_str($Q, 10);

                            if (is_rough($qs, $lo)) {

                                my $pass = 1;

                                if ($rem > 1) {

                                    # n = m*Q must be a Fermat pseudoprime to every base:
                                    # one modular exponentiation instead of factoring Q
                                    Rmpz_mul($N, $m, $Q);
                                    Rmpz_sub_ui($N1, $N, 1);
                                    Rmpz_powm($R, $BASES[0], $N1, $N);
                                    if (Rmpz_cmp_ui($R, 1) != 0) { $pass = 0; ++$fermat_rejects }
                                    $pass = 0 if $pass && !is_almost_prime($rem, $qs);
                                }
                                else {
                                    $pass = 0 if !is_prime($qs);
                                }

                                if ($pass) {
                                    my @f = ($rem == 1) ? ([$qs, 1]) : factor_exp($qs);
                                    if (@f == $rem && $f[0][0] >= $lo) {
                                        my $ok = 1;
                                        Rmpz_mul($N, $m, $Q);
                                        Rmpz_sub_ui($N1, $N, 1);
                                      FACTOR: for my $pe (@f) {
                                            my ($s, $e) = @$pe;
                                            if ($e != 1) { $ok = 0; last }
                                            Rmpz_set_str($T3, "$s", 10);
                                            if ($m_nontrivial && Rmpz_divisible_p($mbase, $T3)) { $ok = 0; last }
                                            if (!class_ok_z($T3))                               { $ok = 0; last }
                                            for my $B_BASE (@BASES) {
                                                Rmpz_powm($R, $B_BASE, $N1, $T3);
                                                if (Rmpz_cmp_ui($R, 1) != 0) {
                                                    $ok = 0;
                                                    last FACTOR;
                                                }
                                            }
                                        }
                                        record($N) if $ok;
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
                    my $p = $P[$i];
                    last if $p > $hi;
                    my $z_mpz = $Z[$i];

                    # z_p must be coprime to m (a prime of m cannot divide both n and n-1)
                    Rmpz_gcd($T, $m, $z_mpz);
                    next if Rmpz_cmp_ui($T, 1) != 0;

                    Rmpz_lcm($child_lcm, $L, $z_mpz);

                    # L divides n-1, hence L < n <= B
                    next if Rmpz_cmp($child_lcm, $B) >= 0;

                    Rmpz_mul_ui($child_m, $m, $p);
                    __SUB__->($d + 1, $i + 1, $rem - 1);
                }

                return;
            }

            # ---- tail: two primes left, p and the terminal prime q --------------------
            #
            # For m2 = m*p and L2 = lcm(L, z_p):
            #   q == m2^(-1) (mod L2),   b_i^(m2-1) == 1 (mod q) for all i,
            #   p < q <= floor(qmax / p), and q belongs to the class
            ++$tail_nodes;

            my $i;
            for ($i = $i0 ; ; ++$i) {
                my $p = $P[$i];
                last if $p > $hi;

                Rmpz_lcm($L2, $L, $Z[$i]);
                Rmpz_mul_ui($M2, $m, $p);

                # m2 has no inverse modulo L2 exactly when gcd(m, z_p) != 1: such primes are
                # rejected here, so no separate gcd test is needed in this loop.
                inv_mod($TT, $M2, $L2) or next;

                # common case: the residue is above the window -> no terminal prime
                Rmpz_fdiv_q_ui($H, $qmax, $p);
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

                Rmpz_set_ui($LO, $p + 2);
                if ($A_matters) {
                    Rmpz_cdiv_q_ui($T2, $aq, $p);
                    Rmpz_set($LO, $T2) if Rmpz_cmp($T2, $LO) > 0;
                }

                if (Rmpz_cmp($TT, $LO) < 0) {
                    Rmpz_sub($T2, $LO, $TT);
                    Rmpz_cdiv_q($T2, $T2, $S);
                    Rmpz_addmul($TT, $T2, $S);
                }
                next if Rmpz_cmp($TT, $H) > 0;

                scan_terminal($M2, $TT, $S, $H, $mbase, $m_nontrivial);
            }

            $tail_primes += $i - $i0;
            return;
        };

        $search->(0, 0, $c);

        return;
    }

    # ---- one class: the squarefree numbers and the numbers divisible by some w^e --------

    my $one = Rmpz_init_set_ui(1);

    my sub search_class ($key, $A) {

        # squarefree numbers
        search_combo($key, $A, $one, $one, 0);

        # numbers divisible by w^e (e >= 2) for simultaneous Wieferich primes w of this class
        my @combos = ([$one, $one, 0]);

        foreach my $w (@WIEF) {
            my ($p, $emax, $z_mpz, $wkey) = @$w;
            next if $wkey ne $key;
            my @new;
            foreach my $cb (@combos) {
                my ($m0, $l0, $r) = @$cb;
                next if $r + 1 > $k;
                for my $e (2 .. $emax) {
                    my $nm = Rmpz_init();
                    Rmpz_ui_pow_ui($nm, $p, $e);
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
            search_combo($key, $A, @$cb);
        }
    }

    # ---- main ---------------------------------------------------------------------------

    my $started = time();

    if ($k == 1) {

        # n = p^e with e >= 2 (simultaneous Wieferich prime powers to all bases)
        Rmpz_sqrt($T, $B);
        die "Range too large\n" if !Rmpz_fits_ulong_p($T);
        wieferich_scan(Rmpz_get_ui($T));

        foreach my $w (@WIEF) {
            my ($p, $emax) = @$w;
            for my $e (2 .. $emax) {
                Rmpz_ui_pow_ui($T, $p, $e);
                last if Rmpz_cmp($T, $B) > 0;
                record($T);
            }
        }
    }
    else {
        # prefix0[j] = product of the j smallest odd primes not dividing any base
        my @prefix0 = (Rmpz_init_set_ui(1));
        {
            my $p = 2;
            for my $j (1 .. $k) {
                do { $p = next_prime($p) } while divides_any_base_ui($p);
                my $z = Rmpz_init();
                Rmpz_mul_ui($z, $prefix0[$j - 1], $p);
                return [] if Rmpz_cmp($z, $B) > 0;
                push @prefix0, $z;
            }
        }

        my $A_eff = Rmpz_init_set($A_orig);
        Rmpz_set($A_eff, $prefix0[$k]) if Rmpz_cmp($A_eff, $prefix0[$k]) < 0;
        return []                      if Rmpz_cmp($A_eff, $B) > 0;

        # Prime tables (and simultaneous Wieferich primes) are complete for [A_eff, B]
        sieve_for(\@prefix0, $k);

        my @keys   = sort { $CMAX{$a} <=> $CMAX{$b} || $a cmp $b } keys %CP;
        my $B_bits = Rmpz_sizeinbase($B, 2);

        for my $key (@keys) {
            last if $CMAX{$key} * $k >= $B_bits;    # primes in class have p > 2^tmax

            my @t = @{$CT{$key}};
            @ce     = map { $_ == 0 ? 0 : $_ - 1 } @t;
            @cr     = map { $_ == 0 ? 1 : -1 } @t;
            $ce_max = max(@ce);

            search_class($key, $A_eff);
        }
    }

    @found = sort { Rmpz_cmp($a, $b) } @found;

    if ($verbose) {
        my $bases_str = join(',', map { Rmpz_get_str($_, 10) } @BASES);
        printf STDERR
"[%s, %s] bases=(%s) k=%d count=%d nodes=%d tails=%d tail_primes=%d forced=%d factorizations=%d fermat_rejects=%d g_runs=%d walk_steps=%d filtered_primes=%d terminal=%d time=%.3f s\n",
          Rmpz_get_str($A_orig, 10), Rmpz_get_str($B, 10), $bases_str, $k, scalar(@found),
          $visited_nodes, $tail_nodes, $tail_primes, $forced_nodes, $factorizations, $fermat_rejects,
          $g_runs, $walk_steps, $filtered_primes, $terminal_hits, time() - $started;
    }

    return \@found;
}

# ---------------------------------------------------------------------------
# Command-line interface
# ---------------------------------------------------------------------------

sub usage ($status = 0) {
    my $fh = $status ? *STDERR : *STDOUT;
    print {$fh} <<'USAGE';
Usage:
  perl strong_psp_range.pl [options] bases k A B

Generate all strong pseudoprimes simultaneously to all given bases (comma-separated,
each >= 2) with exactly k >= 1 distinct prime factors in the range [A, B].

Examples:
  perl strong_psp_range.pl 2,3 2 1 10000000
  perl strong_psp_range.pl 2,3 3 1 5000000000

Options:
  --force-bits=N    Maximum bit length for forced cofactor factoring (64)
  --force-count=N   Always factor directly when at most N candidates remain (16)
  --force-ratio=X   Also factor directly when candidates <= X * estimated loop
                    size (0.75; 0 = use only --force-count)
  --verbose         Print search statistics and factorizations to STDERR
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
usage(2) if @ARGV != 4;

my ($bases_arg, $k, $A, $B) = @ARGV;
my @bases = split(/\s*,\s*/, $bases_arg);

my $terms = strong_fermat_psp_range(
                                    \@bases, $k, $A, $B,
                                    force_bits  => $force_bits,
                                    force_count => $force_count,
                                    force_ratio => $force_ratio,
                                    verbose     => $verbose,
                                   );

foreach my $term (@$terms) {
    say $term;
    say STDERR "  $term = ", join(' * ', map { $_->[1] > 1 ? "$_->[0]^$_->[1]" : $_->[0] } factor_exp("$term"))
      if $verbose;
}
