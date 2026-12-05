#!/usr/bin/env perl

# Search for a counterexample to the Baillie-PSW primality test (strong base-2 Miller-Rabin
# + strong Lucas test with Selfridge parameters).  Runs until it finds one.
#
# Usage:
#   perl bpsw-fast.pl [options]
#
# Options:
#   --jobs=N        worker processes for the prime scan (default: number of CPUs, max 16)
#   --smooth=Y      keep a prime p only if all the odd primes dividing ord_p(2) and the rank of
#                   apparition w_5(p) are <= Y (default: 400)
#   --start=X       first scan bound (default: 2_000_000); the bound is multiplied by --growth
#                   after each round
#   --growth=G      scan bound growth factor per round (default: 4)
#   --max-scan=X    never scan above X (default: 2^62); when reached, only the other
#                   generators and a re-selection with a larger --smooth keep running
#   --gate=B        try the subset-product solver when (pool size) - log2(group size) >= -B
#                   (default: 6)
#   --kmax=K        the meet-in-the-middle table has at most 2^K entries, about 160 bytes each
#                   (default: 22 = ~0.7 GB; K=24 = ~2.7 GB; maximum 24)
#   --ext=N         max number of smooth numbers enumerated by the large-prime generator
#                   per round (default: 3_000_000; 0 disables it)
#   --quiet         less logging
#   --selftest      run the built-in self tests and exit
#   --help          show this help
#
# How the search works
# --------------------
# For a squarefree odd N = p_1 ... p_k (k >= 2, p_i >= 7) with Jacobi symbol (5/N) = -1 the
# Baillie-PSW test (Selfridge: D = 5, P = 1, Q = -1) says "prime" iff
#
#   * strong base-2 test:  o_p | N-1 for all p | N   and  v_2(o_p) is the same for all p
#                          (o_p = ord_p(2)),
#   * strong Lucas test:   w_p | N+1 for all p | N   and  v_2(w_p) is the same for all p
#                          (w_p = rank of apparition of p in the Fibonacci numbers).
#
# So N must satisfy  N == 1 (mod L_-),  N == -1 (mod L_+)  with L_- = lcm(o_p), L_+ = lcm(w_p)
# (they must be coprime apart from a factor 2),  and an odd number of the p have (5/p) = -1.
# That is a SUBSET PRODUCT problem in the group (Z/MZ)^* x Z/2, M = lcm(L_-, L_+).
# Heuristically it has about 2^n / |G| solutions, n = number of usable primes: the search is
# only worth running when n >= log2|G|.
#
# What this program does (compared to the previous version)
# ---------------------------------------------------------
#   * The pool of primes comes from a segmented sieve scan with native 64-bit arithmetic (MPU
#     znorder / lucasumod / factor_exp), not from enumerating divisors of huge smooth numbers
#     and testing millions of candidates with GMP.  The scan finds EVERY prime with smooth
#     (ord_p(2), w_p) in the range, including the "type II" primes the old generator practically
#     never found.  It is spread over several processes.
#   * The allowed prime sets S_- (orders of 2) and S_+ (Fibonacci ranks) are not fixed in
#     advance: for each (v_2(o), v_2(w)) class a greedy selection chooses them to maximize
#     (usable primes) - log2|G|, which is the quantity that decides whether solutions exist.
#   * A generator of large "type I" primes (p-1 and p+1 both smooth, up to 2^62) enumerates
#     smooth numbers p-1 over S_- and tests p+1 over S_+, with machine integers.
#   * The group is represented as a few residues modulo coprime blocks < 2^62 (no discrete
#     logarithm tables: the old code built hash tables with up to 500_000 entries per prime
#     power, again and again); one subset-product step is one or two mulmod calls.
#   * Meet-in-the-middle over Gray-code enumerations, with a compact packed key, a table
#     limit that keeps memory far below 8 GB, and random sub-pools when the pool is larger
#     than the tables.
#   * Every candidate is verified independently with the strong base-2 and strong Lucas tests
#     (GMP) before it is reported.
#
# 32-bit GMP limbs / 32-bit "unsigned long" safety: all the arithmetic is done with native 64-bit
# Perl integers and Math::Prime::Util; Math::GMPz is used only for the final product and always
# through decimal strings (never through *_ui functions with values that may exceed 2^32).

use v5.36;
use strict;
use warnings;

use Config;
use Getopt::Long qw(GetOptions);
use IO::Handle;
use List::Util  qw(shuffle min max);
use POSIX       ();
use Time::HiRes qw(time);

use Math::GMPz        qw(:mpz);
use Math::Prime::Util qw(primes factor_exp znorder lucasumod is_prime mulmod invmod chinese gcd
  valuation divint vecmin is_strong_pseudoprime is_strong_lucas_pseudoprime);
use Math::Prime::Util::GMP ();

die "This script needs a 64-bit Perl (use64bitint)\n" if $Config{ivsize} < 8;

STDOUT->autoflush(1);
STDERR->autoflush(1);

use constant LOG2    => log(2);
use constant MAX_BLK => 4611686018427387904;    # 2^62
use constant NMIN    => 8;                      # smallest pool worth a solver run
use constant EMAX    => 6;                      # largest exponent of an odd prime in an order

my %OPT = (
           jobs     => 0,
           smooth   => 400,
           start    => 2_000_000,
           growth   => 4,
           max_scan => 4611686018427387904,
           gate     => 6,
           kmax     => 22,
           ext      => 3_000_000,
           quiet    => 0,
           selftest => 0,
           help     => 0,
          );

sub logmsg (@msg) {
    return if $OPT{quiet};
    printf STDERR "[%8.1f s] %s\n", time() - $::T0, join('', @msg);
}

sub cpu_count () {
    open(my $fh, '<', '/proc/cpuinfo') or return 1;
    my $n = 0;
    while (<$fh>) { ++$n if /^processor\s*:/ }
    close $fh;
    return $n || 1;
}

# ---------------------------------------------------------------------------
# Profile of a prime: orders of 2 and Fibonacci ranks
# ---------------------------------------------------------------------------

# Returns undef or [p, c5, t, w, \@o, \@wr] where
#   c5 = 1 if (5/p) = -1,  t = v_2(ord_p(2)),  w = v_2(rank of apparition),
#   @o, @wr = [q, e] for the ODD primes q^e || ord_p(2) and q^e || rank (all q <= Y, e <= EMAX,
#   disjoint sets), and the 2-adic classes are compatible.
sub prime_profile ($p, $Y) {

    my $c5 = ($p % 5 == 2 || $p % 5 == 3) ? 1 : 0;

    my $ord = znorder(2, $p);
    my (@o, %so);
    my $t = 0;
    for my $f (factor_exp($ord)) {
        my ($q, $e) = @$f;
        if ($q == 2) { $t = $e; next }
        return undef if $q > $Y || $e > EMAX;
        push @o, [$q, $e];
        $so{$q} = 1;
    }

    # rank of apparition: the least w | (p - (5/p)) with F_w == 0 (mod p)
    my $r = $c5 ? $p + 1 : $p - 1;
    my $w = $r;
    for my $f (factor_exp($r)) {
        my ($q, $e) = @$f;
        for (1 .. $e) {
            last if $w % $q;
            my $c = divint($w, $q);
            last if lucasumod(1, -1, $c, $p) != 0;
            $w = $c;
        }
    }

    my (@wr, $w2);
    $w2 = 0;
    for my $f (factor_exp($w)) {
        my ($q, $e) = @$f;
        if ($q == 2) { $w2 = $e; next }
        return undef if $q > $Y || $e > EMAX || $so{$q};
        push @wr, [$q, $e];
    }

    # N == 1 (mod 2^t) and N == -1 (mod 2^w2) are compatible only if min(t, w2) <= 1
    return undef if $t >= 2 && $w2 >= 2;

    return [$p, $c5, $t, $w2, \@o, \@wr];
}

sub scan_range_local ($lo, $hi, $Y) {
    my @items;
    $lo = 7        if $lo < 7;
    return \@items if $lo > $hi;

    # primes() works in chunks to keep the memory small
    my $step = 4_000_000;
    for (my $a = $lo ; $a <= $hi ; $a += $step) {
        my $b = $a + $step - 1;
        $b = $hi if $b > $hi;
        for my $p (@{primes($a, $b)}) {
            next if $p == 7 && 0;
            my $it = prime_profile($p, $Y);
            push @items, $it if $it;
        }
    }
    return \@items;
}

sub encode_item ($it) {
    my ($p, $c5, $t, $w, $o, $wr) = @$it;
    return join(' ', $p, $c5, $t, $w, join(',', map { "$_->[0]:$_->[1]" } @$o), join(',', map { "$_->[0]:$_->[1]" } @$wr));
}

sub decode_item ($line) {
    my ($p, $c5, $t, $w, $o, $wr) = split / /, $line, 6;
    $wr //= '';
    $o  //= '';
    return [$p, $c5, $t, $w, [map { [split /:/] } split /,/, $o], [map { [split /:/] } split /,/, $wr]];
}

# Scan [lo, hi] with several processes; each child writes its items to a temporary file.
sub scan_range ($lo, $hi, $Y, $jobs) {
    return scan_range_local($lo, $hi, $Y) if $jobs <= 1 || $hi - $lo < 2_000_000;

    my $span = int(($hi - $lo + 1) / ($jobs * 4)) + 1;
    my @tasks;
    for (my $a = $lo ; $a <= $hi ; $a += $span) {
        push @tasks, [$a, min($a + $span - 1, $hi)];
    }

    my $dir = "/tmp/bpsw-scan-$$";
    mkdir $dir;

    my (%running, @done_files);
    my $idx = 0;
    while ($idx < @tasks || %running) {
        while ($idx < @tasks && keys(%running) < $jobs) {
            my ($a, $b) = @{$tasks[$idx]};
            my $file = "$dir/part.$idx";
            my $pid  = fork();
            die "fork failed: $!\n" if !defined $pid;
            if ($pid == 0) {
                my $items = scan_range_local($a, $b, $Y);
                open(my $fh, '>', "$file.tmp") or POSIX::_exit(1);
                print $fh encode_item($_), "\n" for @$items;
                close $fh;
                rename("$file.tmp", $file);
                POSIX::_exit(0);
            }
            $running{$pid} = $file;
            push @done_files, $file;
            ++$idx;
        }
        my $pid = wait();
        last if $pid < 0;
        delete $running{$pid};
    }

    my @items;
    for my $file (@done_files) {
        open(my $fh, '<', $file) or die "Missing scan result $file (a worker failed)\n";
        while (my $line = <$fh>) {
            chomp $line;
            push @items, decode_item($line);
        }
        close $fh;
        unlink $file;
    }
    rmdir $dir;

    return \@items;
}

# ---------------------------------------------------------------------------
# Large "type I" primes: p - 1 smooth over S_- and p + 1 smooth over S_+ (machine integers)
# ---------------------------------------------------------------------------

# $sel: selection (see greedy_select).  Enumerates p - 1 = 2^a * prod q^e (q in S_-) < 2^62
sub extend_type1 ($sel, $Y, $limit_count, $seen) {

    my @minus = sort { $a <=> $b } map { $_->[0] } grep { $_->[1] eq 'o' } @{$sel->{list}};
    my %cap_o = map  { $_->[0] => $_->[2] } grep { $_->[1] eq 'o' } @{$sel->{list}};
    my %cap_w = map  { $_->[0] => $_->[2] } grep { $_->[1] eq 'w' } @{$sel->{list}};
    return [] if !@minus || !%cap_w;

    my @new;
    my $count = 0;
    my $max_a = 61;

    my $dfs;
    $dfs = sub ($idx, $d) {
        return if $count >= $limit_count;
        if ($idx == @minus) {
            for (my $a = 1 ; ; ++$a) {
                my $n = $d << $a;
                last if $n >= MAX_BLK || ($n >> $a) != $d;
                ++$count;
                my $p = $n + 1;
                next if $p < 7;
                my $r5 = $p % 5;
                next if $r5 != 2 && $r5 != 3;
                next if $seen->{$p};
                my $p1 = $p + 1;

                # p + 1 must be smooth over S_+ (odd part), within the exponent caps
                my $ok = 1;
                for my $f (factor_exp($p1)) {
                    my ($q, $e) = @$f;
                    next if $q == 2;
                    if (!exists $cap_w{$q} || $e > $cap_w{$q}) { $ok = 0; last }
                }
                next if !$ok;
                next if !is_prime($p);
                my $it = prime_profile($p, $Y);
                if ($it) {
                    $seen->{$p} = 1;
                    push @new, $it;
                }
            }
            return;
        }
        my $q  = $minus[$idx];
        my $cp = 1;
        for my $e (0 .. ($cap_o{$q} // 1)) {
            my $nd = $d * $cp;
            last if $nd >= MAX_BLK / 2;
            $dfs->($idx + 1, $nd);
            last if $count >= $limit_count;
            $cp *= $q;
            last if $cp >= MAX_BLK;
        }
    };
    $dfs->(0, 1);
    undef $dfs;

    return \@new;
}

# ---------------------------------------------------------------------------
# Greedy selection of the prime sets S_- / S_+ (with exponent caps) for one (t, w) class
# ---------------------------------------------------------------------------

# log2 of the expected number of solutions: (2^n - n - 1) subsets of size >= 2 over |G| = 2^bits
sub log2_solutions ($n, $bits) {
    return -50 - $bits if $n < 3;
    my $subsets = $n > 50 ? $n : log(2**$n - $n - 1) / LOG2;
    return $subsets - $bits;
}

sub phi_bits ($q, $e) {
    return 0                                              if $e <= 0;
    return log($q - 1) / LOG2 + ($e - 1) * log($q) / LOG2 if $q > 2;
    return $e - 1;
}

# $items: arrayref of profile items of one class.  Returns the best snapshot:
#   { list => [[q, side, cap], ...], pool => [items], bits => log2|G|, margin => n - bits }
sub greedy_select ($items, $max_bits) {

    # requirements of each item: [key, q, e]
    my @reqs;
    for my $it (@$items) {
        my @r;
        push @r,    ["o$_->[0]", $_->[0], $_->[1]] for @{$it->[4]};
        push @r,    ["w$_->[0]", $_->[0], $_->[1]] for @{$it->[5]};
        push @reqs, \@r;
    }

    my (%allow, %side_of);
    my $bits = 1;    # the Z/2 coordinate (Jacobi symbol)
    my $best;

    for my $iter (1 .. 400) {

        # status of every item
        my ($enabled, %gain) = (0);
        for my $i (0 .. $#$items) {
            my $it = $items->[$i];
            next if $side_of{$it->[0]};    # a prime of S can not divide N
            my $r = $reqs[$i];
            my ($nmiss, @miss) = (0);
            my $bad = 0;
            for my $q (@$r) {
                my ($key, $qq, $e) = @$q;
                my $sd = substr($key, 0, 1);
                if (exists $side_of{$qq} && $side_of{$qq} ne $sd) { $bad = 1; last }
                if (($allow{$key} // 0) < $e)                     { push @miss, $q }
            }
            next if $bad;
            if (!@miss) { ++$enabled; next }
            next if @miss > 3;
            my $wgt = 1 / (@miss * @miss);
            push @{$gain{$_->[0]}}, [$_->[2], $wgt, $_->[1]] for @miss;
        }

        # record the snapshot
        my $margin = log2_solutions($enabled, $bits + 2 * phi_bits(2, max(@{$items->[0]}[2, 3])) * 0);

        # Smaller pools always look better (the pool grows slower than log2|G|), so only
        # snapshots with a pool large enough to be worth a solver run are compared.
        my $snap = {margin => $margin, n => $enabled, bits => $bits, allow => {%allow}, side_of => {%side_of}};
        if ($enabled >= NMIN) {
            $best = $snap if !$best || $best->{n} < NMIN || $margin > $best->{margin};
        }
        elsif (!$best || ($best->{n} < NMIN && $enabled >= $best->{n})) {
            $best = $snap;
        }
        last if $bits > $max_bits;

        # best action: raise key to exponent e
        my ($bkey, $be, $bscore, $bq);
        for my $key (keys %gain) {
            my $q = $gain{$key}[0][2];
            next if exists $side_of{$q} && $side_of{$q} ne substr($key, 0, 1);
            my $cur = $allow{$key} // 0;
            my %by_e;
            $by_e{$_->[0]} += $_->[1] for @{$gain{$key}};
            my $acc = 0;
            for my $e (sort { $a <=> $b } keys %by_e) {
                $acc += $by_e{$e};
                my $dc = phi_bits($q, $e) - phi_bits($q, $cur);
                $dc = 0.5 if $dc < 0.5;
                my $s = $acc / $dc;
                if (!defined $bscore || $s > $bscore) { ($bkey, $be, $bscore, $bq) = ($key, $e, $s, $q) }
            }
        }
        last if !defined $bkey;

        my $cur = $allow{$bkey} // 0;
        $bits += phi_bits($bq, $be) - phi_bits($bq, $cur);
        $allow{$bkey} = $be;
        $side_of{$bq} = substr($bkey, 0, 1);
    }

    return undef if !$best;

    # build the pool of the best snapshot
    my ($allow, $side_of) = ($best->{allow}, $best->{side_of});
    my @pool;
  ITEM: for my $i (0 .. $#$items) {
        my $it = $items->[$i];
        next if $side_of->{$it->[0]};
        for my $q (@{$reqs[$i]}) {
            my ($key, $qq, $e) = @$q;
            next ITEM if ($allow->{$key} // 0) < $e;
            next ITEM if exists $side_of->{$qq} && $side_of->{$qq} ne substr($key, 0, 1);
        }
        push @pool, $it;
    }

    # exact exponents actually used and the exact group size
    my (%used, @list);
    for my $it (@pool) {
        $used{"o$_->[0]"} = max($used{"o$_->[0]"} // 0, $_->[1]) for @{$it->[4]};
        $used{"w$_->[0]"} = max($used{"w$_->[0]"} // 0, $_->[1]) for @{$it->[5]};
    }
    my $ebits = 1;
    for my $key (sort keys %used) {
        my $q = substr($key, 1);
        push @list, [$q, substr($key, 0, 1), $used{$key}];
        $ebits += phi_bits($q, $used{$key});
    }

    my ($t, $w) = @{$pool[0]}[2, 3] if @pool;
    ($t, $w) = @{$items->[0]}[2, 3] if !@pool;
    my $e2 = max($t, $w);
    $ebits += phi_bits(2, $e2);

    return {
            list   => \@list,
            pool   => \@pool,
            bits   => $ebits,
            n      => scalar(@pool),
            margin => log2_solutions(scalar(@pool), $ebits),
            t      => $t,
            w      => $w,
           };
}

# ---------------------------------------------------------------------------
# The group: residues modulo coprime blocks
# ---------------------------------------------------------------------------

# Returns { mods => [...], target => [...], rows => [[res, inv, c5, p], ...] } or undef.
sub build_group ($sel) {
    my @pool = @{$sel->{pool}};
    return undef if @pool < 2;

    my ($t, $w) = ($sel->{t}, $sel->{w});

    # prime powers of M with their residue condition: N == +1 (side o) or N == -1 (side w)
    my @pp;
    for my $x (@{$sel->{list}}) {
        my ($q, $side, $e) = @$x;
        my $qe = $q**$e;
        return undef if $qe >= MAX_BLK / 2;
        push @pp, [$qe, $side eq 'o' ? 1 : $qe - 1];
    }
    my $e2 = max($t, $w);
    if ($e2 >= 1) {
        my $qe = 2**$e2;
        push @pp, [$qe, ($t >= $w) ? 1 : $qe - 1];    # (the other one is <= 1: N odd)
    }

    # pack the prime powers into blocks below 2^62 (first fit, largest first)
    my @blocks;
    for my $x (sort { $b->[0] <=> $a->[0] } @pp) {
        my $placed = 0;
        for my $b (@blocks) {
            if ($b->{mod} < MAX_BLK / $x->[0]) {
                $b->{mod} *= $x->[0];
                push @{$b->{parts}}, $x;
                $placed = 1;
                last;
            }
        }
        push @blocks, {mod => $x->[0], parts => [$x]} if !$placed;
    }

    my (@mods, @target);
    for my $b (@blocks) {
        my @cong = map { [$_->[1], $_->[0]] } @{$b->{parts}};
        my $r    = @cong == 1 ? $cong[0][0] % $cong[0][1] : chinese(@cong);
        return undef if !defined $r;
        push @mods,   $b->{mod};
        push @target, $r;
    }

    my @rows;
    for my $it (@pool) {
        my $p = $it->[0];
        my (@res, @inv);
        for my $j (0 .. $#mods) {
            my $r = $p % $mods[$j];
            my $i = invmod($r, $mods[$j]);
            return undef if !defined $i;
            push @res, $r;
            push @inv, $i;
        }
        push @rows, [\@res, \@inv, $it->[1], $p];
    }

    return {mods => \@mods, target => \@target, rows => \@rows};
}

# ---------------------------------------------------------------------------
# Subset product by meet in the middle with Gray codes
# ---------------------------------------------------------------------------

# Find a subset S (|S| >= 2, odd number of c5 = 1) of the rows with  prod_{i in S} res_i == target
# in every block.  Returns arrayref of row indices, or undef.
sub mitm_solve ($grp, $kmax, $indices) {
    my @idx = @$indices;
    my $n   = @idx;
    return undef if $n < 4;

    my $nb   = scalar(@{$grp->{mods}});
    my @mods = @{$grp->{mods}};
    my @rows = @{$grp->{rows}}[@idx];

    my $k = int($n / 2);
    $k = $kmax if $k > $kmax;
    my $k2 = $n - $k;
    $k2 = $kmax if $k2 > $kmax;

    my @left  = (0 .. $k - 1);
    my @right = ($n - $k2 .. $n - 1);

    my %LOG = map { (1 << $_) => $_ } 0 .. 40;

    # left table
    my %H;
    {
        my @cur  = (1) x $nb;
        my $par  = 0;
        my $mask = 0;
        $H{pack('Q*', @cur, $par)} = 0;
        for (my $s = 1 ; $s < (1 << $k) ; ++$s) {
            my $bit = $LOG{$s & -$s};
            my $row = $rows[$left[$bit]];
            if ($mask & (1 << $bit)) {
                $mask ^= (1 << $bit);
                $cur[$_] = mulmod($cur[$_], $row->[1][$_], $mods[$_]) for 0 .. $nb - 1;
            }
            else {
                $mask |= (1 << $bit);
                $cur[$_] = mulmod($cur[$_], $row->[0][$_], $mods[$_]) for 0 .. $nb - 1;
            }
            $par ^= $row->[2];
            my $key = pack('Q*', @cur, $par);
            $H{$key} = $mask if !exists $H{$key} || $H{$key} == 0;
        }
    }

    # right side: u = target / (product of the right subset);  need left product == u
    my @u    = @{$grp->{target}};
    my $par  = 1;                   # needed parity of the left subset = 1 xor parity(right)
    my $mask = 0;
    my $found;

    my $check = sub ($m1, $m2) {
        my @chosen = ((map { $left[$_] } grep { $m1 & (1 << $_) } 0 .. $k - 1), (map { $right[$_] } grep { $m2 & (1 << $_) } 0 .. $k2 - 1));
        return @chosen >= 2 ? \@chosen : undef;
    };

    if (exists $H{pack('Q*', @u, $par)}) {
        my $r = $check->($H{pack('Q*', @u, $par)}, 0);
        $found = $r if $r;
    }

    for (my $s = 1 ; !$found && $s < (1 << $k2) ; ++$s) {
        my $bit = $LOG{$s & -$s};
        my $row = $rows[$right[$bit]];
        if ($mask & (1 << $bit)) {
            $mask ^= (1 << $bit);
            $u[$_] = mulmod($u[$_], $row->[0][$_], $mods[$_]) for 0 .. $nb - 1;
        }
        else {
            $mask |= (1 << $bit);
            $u[$_] = mulmod($u[$_], $row->[1][$_], $mods[$_]) for 0 .. $nb - 1;
        }
        $par ^= $row->[2];
        my $key = pack('Q*', @u, $par);
        if (exists $H{$key}) {
            my $r = $check->($H{$key}, $mask);
            $found = $r if $r;
        }
    }

    undef %H;
    return undef if !$found;
    return [map { $idx[$_] } @$found];
}

# ---------------------------------------------------------------------------
# Independent verification of a Baillie-PSW counterexample
# ---------------------------------------------------------------------------

sub verify_bpsw_counterexample ($primes) {
    my @ps = sort { $a <=> $b } @$primes;
    return 0 if @ps < 2;

    my $N    = Rmpz_init_set_str('1', 10);
    my $t    = Rmpz_init();
    my $last = 0;
    for my $p (@ps) {
        return 0 if $p == $last;
        return 0 if !is_prime($p);
        $last = $p;
        Rmpz_set_str($t, "$p", 10);
        Rmpz_mul($N, $N, $t);
    }

    my $ns = Rmpz_get_str($N, 10);
    return 0 if !is_strong_pseudoprime($ns, 2);
    return 0 if !is_strong_lucas_pseudoprime($ns);
    return 0 if Math::Prime::Util::GMP::is_prime($ns) && 0;
    return ($N, $ns);
}

# ---------------------------------------------------------------------------
# Self tests
# ---------------------------------------------------------------------------

sub selftest () {
    my $fail = 0;
    my $ok   = sub ($cond, $name) { printf "%-60s %s\n", $name, $cond ? 'ok' : 'FAILED'; ++$fail if !$cond };

    # 1. profiles agree with the definitions
    my $good = 1;
    for my $p (@{primes(7, 3000)}) {
        my $it = prime_profile($p, 100000) or next;
        my $o  = znorder(2, $p);
        my $c5 = $it->[1];
        my $w  = 0;
        my ($a, $b) = (0, 1);    # Fibonacci mod p
        for my $i (1 .. $p + 2) {
            ($a, $b) = ($b, ($a + $b) % $p);
            if ($a == 0) { $w = $i; last }
        }
        my $pw = 1;
        $pw *= $_->[0]**$_->[1] for @{$it->[5]};
        my $po = 1;
        $po *= $_->[0]**$_->[1] for @{$it->[4]};
        $good = 0 if ($po << $it->[2]) != $o || ($pw << $it->[3]) != $w;
        $good = 0 if $c5 != ((($p % 5 == 2) || ($p % 5 == 3)) ? 1 : 0);
    }
    $ok->($good, 'prime profiles (ord_p(2), rank of apparition)');

    # 2. meet in the middle finds planted solutions (random primes, random subsets, 1-3 blocks)
    srand(12345);
    my $planted = 1;
    for my $trial (1 .. 6) {
        my @pr = @{primes(10_000, 200_000)};
        @pr = (shuffle(@pr))[0 .. 17];
        my @mods = ($trial % 2) ? (1000000007 * 3, 998244353) : (4611686018427387847);
        @mods = (1000003, 999983, 1000033) if $trial == 3;
        my @rows;
        for my $p (@pr) {
            my (@r, @i);
            for my $m (@mods) {
                my $r = $p % $m;
                if (!defined invmod($r, $m)) { $r = $p % $m + 1 }
                push @r, $r;
                push @i, invmod($r, $m);
            }
            push @rows, [\@r, \@i, $p & 1 ? int(rand(2)) : 0, $p];
        }

        # plant a subset of size 5 with an odd parity
        my @pick = (shuffle(0 .. 17))[0 .. 4];
        my $par  = 0;
        $par ^= $rows[$_][2] for @pick;
        $rows[$pick[0]][2] ^= 1 if $par == 0;
        $par = 0;
        $par ^= $rows[$_][2] for @pick;
        my @target;

        for my $j (0 .. $#mods) {
            my $v = 1;
            $v = mulmod($v, $rows[$_][0][$j], $mods[$j]) for @pick;
            push @target, $v;
        }
        my $grp = {mods => \@mods, target => \@target, rows => \@rows};
        my $res = mitm_solve($grp, 12, [0 .. 17]);
        if (!$res) { $planted = 0; next }
        my ($pp, @tt) = (0, ());
        my $parity = 0;
        for my $j (0 .. $#mods) {
            my $v = 1;
            $v       = mulmod($v, $rows[$_][0][$j], $mods[$j]) for @$res;
            $planted = 0 if $v != $target[$j];
        }
        $parity ^= $rows[$_][2] for @$res;
        $planted = 0 if $parity != 1 || @$res < 2;
    }
    $ok->($planted, 'meet-in-the-middle finds planted subset products');

    # 3. the CRT target satisfies N == 1 (mod L_-) and N == -1 (mod L_+)
    my @items;
    my $it_all = scan_range_local(7, 3000000, 300);
    my %by;
    push @{$by{"$_->[2],$_->[3]"}}, $_ for @$it_all;
    my $tested = 0;
    my $tgood  = 1;
    for my $key (sort keys %by) {
        next if @{$by{$key}} < 6;
        my $sel = greedy_select($by{$key}, 40) or next;
        next if $sel->{n} < 2;
        my $grp = build_group($sel) or next;
        my ($Lm, $Lp) = (Rmpz_init_set_str('1', 10), Rmpz_init_set_str('1', 10));
        my $tq = Rmpz_init();
        for my $it (@{$sel->{pool}}) {
            my $o = znorder(2, $it->[0]);
            my $r = $it->[1] ? $it->[0] + 1 : $it->[0] - 1;
            my $w = $r;
            for my $f (factor_exp($r)) {
                my ($q, $e) = @$f;
                for (1 .. $e) { last if $w % $q; my $c = divint($w, $q); last if lucasumod(1, -1, $c, $it->[0]) != 0; $w = $c }
            }
            Rmpz_set_str($tq, "$o", 10);
            Rmpz_lcm($Lm, $Lm, $tq);
            Rmpz_set_str($tq, "$w", 10);
            Rmpz_lcm($Lp, $Lp, $tq);
        }

        # reconstruct a number from the block residues and check it
        my @cong = map { [$grp->{target}[$_], $grp->{mods}[$_]] } 0 .. $#{$grp->{mods}};
        my $x    = @cong == 1 ? $cong[0][0] : chinese(@cong);
        my $xs   = Rmpz_init_set_str("$x", 10);
        my $m1   = Rmpz_init();
        Rmpz_mod($m1, $xs, $Lm);
        $tgood = 0 if Rmpz_cmp_ui($m1, 1) != 0 && Rmpz_cmp_ui($Lm, 1) != 0;
        Rmpz_add_ui($xs, $xs, 1);
        Rmpz_mod($m1, $xs, $Lp);
        $tgood = 0 if Rmpz_sgn($m1) != 0;
        ++$tested;
    }
    $ok->($tgood && $tested > 0, "CRT targets satisfy N=1 mod L-, N=-1 mod L+ ($tested classes)");

    # 4. verification rejects ordinary composites and primes
    $ok->(!scalar(verify_bpsw_counterexample([7, 11])), 'verify: 77 is not a BPSW pseudoprime');
    $ok->(!scalar(verify_bpsw_counterexample([7, 7])),  'verify: repeated factor rejected');

    printf "%d failure(s)\n", $fail;
    return $fail;
}

# ---------------------------------------------------------------------------
# Continuous driver
# ---------------------------------------------------------------------------

sub report_solution ($primes) {
    my ($N, $ns) = verify_bpsw_counterexample($primes);
    return 0 if !$N;
    say "";
    say "*** BAILLIE-PSW COUNTEREXAMPLE FOUND ***";
    say "Number of prime factors : ", scalar(@$primes);
    say "Decimal digits of N     : ", length($ns);
    say "Bit length of N         : ", Rmpz_sizeinbase($N, 2);
    say "Prime factors           : ", join(' * ', sort { $a <=> $b } @$primes);
    say "N = $ns";
    return 1;
}

sub search_continuously () {

    my $jobs = $OPT{jobs} || min(16, cpu_count());
    my $Y    = $OPT{smooth};
    my (@items, %seen);
    my $lo               = 7;
    my $X                = $OPT{start};
    my $round            = 0;
    my $best_margin_ever = -1e9;

    logmsg("jobs=$jobs smooth=$Y start=$X growth=$OPT{growth} gate=$OPT{gate} kmax=$OPT{kmax}");

    while (1) {
        ++$round;

        # ---- 1. extend the prime scan ---------------------------------------------------
        if ($lo <= $OPT{max_scan}) {
            my $hi  = $X > $OPT{max_scan} ? $OPT{max_scan} : $X;
            my $new = scan_range($lo, $hi, $Y, $jobs);
            for my $it (@$new) {
                next if $seen{$it->[0]}++;
                push @items, $it;
            }
            logmsg(sprintf("round %d: scanned (%d, %d]: +%d primes, pool of candidates %d", $round, $lo - 1, $hi, scalar(@$new), scalar(@items)));
            $lo = $hi + 1;
            $X  = int($X * $OPT{growth});
        }
        else {
            # the scan is complete: allow larger smoothness bounds and rescan
            $Y = int($Y * 1.5);
            logmsg("scan limit reached, raising --smooth to $Y and rescanning");
            @items         = ();
            %seen          = ();
            $lo            = 7;
            $X             = $OPT{start};
            $OPT{max_scan} = $OPT{max_scan};
            next;
        }

        # ---- 2. selection per (t, w) class ---------------------------------------------
        my %by;
        push @{$by{"$_->[2],$_->[3]"}}, $_ for @items;

        my @cands;
        for my $key (sort keys %by) {
            my $cl = $by{$key};
            next if @$cl < 4;
            my $sel = greedy_select($cl, 120);
            next if !$sel;
            push @cands, [$key, $sel];
        }

        # ---- 3. large type I primes for the best classes ---------------------------------
        if ($OPT{ext} > 0) {
            for my $c (sort { $b->[1]{margin} <=> $a->[1]{margin} } @cands) {
                my $extra = extend_type1($c->[1], $Y, $OPT{ext}, \%seen);
                if (@$extra) {
                    push @items, @$extra;
                    logmsg(sprintf("  class (%s): +%d large type-I primes", $c->[0], scalar(@$extra)));
                    my @cl  = grep { "$_->[2],$_->[3]" eq $c->[0] } @items;
                    my $sel = greedy_select(\@cl, 120);
                    $c->[1] = $sel if $sel;
                }
                last;
            }
        }

        @cands = sort { $b->[1]{margin} <=> $a->[1]{margin} } @cands;
        my $best = $cands[0];

        if ($best) {
            my $s = $best->[1];
            $best_margin_ever = $s->{margin} if $s->{margin} > $best_margin_ever;
            logmsg(
                   sprintf(
                           "  best class (%s): pool=%d, log2|G|=%.1f, margin=%.1f (need > 0); best ever %.1f",
                           $best->[0], $s->{n}, $s->{bits}, $s->{margin}, $best_margin_ever
                          )
                  );
        }

        # ---- 4. subset product -------------------------------------------------------------
        for my $c (@cands) {
            my $s = $c->[1];
            next if $s->{margin} < -$OPT{gate};
            my $grp    = build_group($s) or next;
            my $n      = scalar(@{$grp->{rows}});
            my $cap    = 2 * $OPT{kmax};
            my $trials = $n <= $cap ? 1 : 12;
            logmsg(sprintf("  solving class (%s): n=%d, blocks=%d, log2|G|=%.1f, trials=%d", $c->[0], $n, scalar(@{$grp->{mods}}), $s->{bits}, $trials));
            for my $trial (1 .. $trials) {
                my @idx = (0 .. $n - 1);
                @idx = (shuffle(@idx))[0 .. $cap - 1] if $n > $cap;
                my $res = mitm_solve($grp, $OPT{kmax}, \@idx);
                next if !$res;
                my @primes = map { $grp->{rows}[$_][3] } @$res;
                return \@primes if report_solution(\@primes);
                logmsg("  a solution failed the independent verification (bug?), continuing");
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

GetOptions(
           'jobs=i'     => \$OPT{jobs},
           'smooth=i'   => \$OPT{smooth},
           'start=i'    => \$OPT{start},
           'growth=f'   => \$OPT{growth},
           'max-scan=s' => \$OPT{max_scan},
           'gate=f'     => \$OPT{gate},
           'kmax=i'     => \$OPT{kmax},
           'ext=i'      => \$OPT{ext},
           'quiet!'     => \$OPT{quiet},
           'selftest!'  => \$OPT{selftest},
           'help|h!'    => \$OPT{help},
          )
  or die "Try --help\n";

if ($OPT{help}) {
    open(my $fh, '<', $0) or exit 0;
    my $on = 0;
    while (<$fh>) {
        last                if /^# How the search works/;
        print substr($_, 2) if /^# Usage/ .. 1 and /^#/;
    }
    exit 0;
}

$::T0 = time();

exit(selftest() ? 1 : 0) if $OPT{selftest};

die "--kmax must be between 8 and 24 (the left table needs about 160 bytes per entry: K=22 ~ 0.7 GB, K=24 ~ 2.7 GB)\n" if $OPT{kmax} < 8 || $OPT{kmax} > 24;
die "--growth must be > 1\n"                                                                                           if $OPT{growth} <= 1;

search_continuously();
