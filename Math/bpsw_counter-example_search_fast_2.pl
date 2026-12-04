#!/usr/bin/env perl

# Search for a counterexample to the Baillie-PSW primality test (strong base-2 Miller-Rabin
# + strong Lucas test with Selfridge parameters).  Runs until it finds one.
#
# Usage:
#   perl bpsw_counter-example_search_fast_2.pl [options]
#
# Options:
#   --smooth=Y      keep a prime p only if all the odd primes dividing ord_p(2) and the rank of
#                   apparition w_5(p) are <= Y (default: 400)
#   --start=X       first scan bound (default: 2_000_000); the bound is multiplied by --growth
#                   after each round
#   --growth=G      scan bound growth factor per round (default: 4)
#   --max-scan=X    never scan above X (default: 2^62); when reached, only the other
#                   generators and a re-selection with a larger --smooth keep running
#   --gate=B        try the subset-product solver when (pool size) - log2(group size) >= -B
#                   (default: 6)
#   --kmax=K        the meet-in-the-middle tables have at most 2^K entries (default: 22; K=23
#                   needs ~2 GB of RAM, K=24 ~4 GB)
#   --ext=N         max number of smooth numbers enumerated by the large-prime generator
#                   per round (default: 3_000_000; 0 disables it)
#   --quiet         less logging
#   --selftest      run the built-in self tests and exit
#   --help          show this help

use v5.36;
use strict;
use warnings;

use Config;
use Getopt::Long qw(GetOptions);
use IO::Handle;
use List::Util  qw(shuffle min max);
use Time::HiRes qw(time);

use Math::GMPz        qw(:mpz);
use Math::Prime::Util qw(primes factor_exp znorder lucasumod is_prime mulmod invmod
  chinese divint kronecker is_strong_pseudoprime
  is_strong_lucas_pseudoprime);
use Math::Prime::Util::GMP ();

die "This script needs a 64-bit Perl (use64bitint)\n" if $Config{ivsize} < 8;

STDOUT->autoflush(1);
STDERR->autoflush(1);

use constant LOG2    => log(2);
use constant MAX_BLK => 4611686018427387904;    # 2^62
use constant EMAX    => 6;                      # largest exponent of an odd prime in an order

# 16-bit trailing zero count lookup table for fast Gray-code bit extraction
my @TZ16 = map {
    my $v = $_;
    my $c = 0;
    if ($v) {
        while (($v & 1) == 0) { ++$c; $v >>= 1 }
    }
    $c;
} 0 .. 65535;

my %OPT = (
           smooth   => 400,
           start    => 2_000_000,
           growth   => 4,
           max_scan => MAX_BLK,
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

    # Rank of apparition: the least w | (p - (5/p)) with F_w == 0 (mod p).
    # Test primes q > Y or q in %so first so non-smooth ranks fail in one lucasumod call.
    my $r  = $c5 ? $p + 1 : $p - 1;
    my $w  = $r;
    my $w2 = 0;
    my (@pri, @sec, @wr);

    for my $f (factor_exp($r)) {
        if ($f->[0] > $Y || exists $so{$f->[0]}) {
            push @pri, $f;
        }
        else {
            push @sec, $f;
        }
    }

    for my $f (@pri, @sec) {
        my ($q, $e) = @$f;
        my $rem = $e;
        while ($rem > 0) {
            my $c = divint($w, $q);
            last if lucasumod(1, -1, $c, $p) != 0;
            $w = $c;
            --$rem;
        }
        next if $rem == 0;
        if ($q == 2) {
            $w2 = $rem;
            return undef if $t >= 2 && $w2 >= 2;
        }
        else {
            return undef if $q > $Y || $rem > EMAX || exists $so{$q};
            push @wr, [$q, $rem];
        }
    }

    return [$p, $c5, $t, $w2, \@o, \@wr];
}

sub scan_range ($lo, $hi, $Y) {
    my @items;
    $lo = 7        if $lo < 7;
    return \@items if $lo > $hi;

    my $step = 4_000_000;
    for (my $a = $lo ; $a <= $hi ; $a += $step) {
        my $b = $a + $step - 1;
        $b = $hi if $b > $hi;
        for my $p (@{primes($a, $b)}) {
            my $it = prime_profile($p, $Y);
            push @items, $it if $it;
        }
    }
    return \@items;
}

# ---------------------------------------------------------------------------
# Large "type I" primes: p - 1 smooth over S_- and p + 1 smooth over S_+ (machine integers)
# ---------------------------------------------------------------------------

sub extend_type1 ($sel, $Y, $limit_count, $seen) {
    my @minus = sort { $a <=> $b } map { $_->[0] } grep { $_->[1] eq 'o' } @{$sel->{list}};
    my %cap_o = map  { $_->[0] => $_->[2] } grep { $_->[1] eq 'o' } @{$sel->{list}};
    my %cap_w = map  { $_->[0] => $_->[2] } grep { $_->[1] eq 'w' } @{$sel->{list}};
    return [] if !@minus || !%cap_w;

    my $min_a    = max(1, $sel->{t});
    my $req_w    = $sel->{w};
    my $w_mask   = $req_w >= 2 ? (1 << ($req_w - 1)) - 1 : 0;
    my $half_blk = divint(MAX_BLK, 2);

    my @new;
    my $count = 0;

    my $dfs;
    $dfs = sub ($idx, $d) {
        return if $count >= $limit_count;
        if ($idx == @minus) {
            if ($req_w >= 2) {
                return if $min_a > 1;
                return if (($d + 1) & $w_mask) != 0;
            }
            my $max_step = $req_w >= 2 ? 1 : 61;
            for my $a ($min_a .. $max_step) {
                my $n = $d << $a;
                last if $n >= MAX_BLK || ($n >> $a) != $d;
                my $p  = $n + 1;
                my $r5 = $p % 5;
                next if $r5 != 2 && $r5 != 3;
                next if $seen->{$p};
                ++$count;
                last if $count > $limit_count;

                my $p1 = $p + 1;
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
        my $q     = $minus[$idx];
        my $d_lim = divint($half_blk, $d);
        my $q_lim = divint(MAX_BLK,   $q);
        my $cp    = 1;
        for my $e (0 .. ($cap_o{$q} // 1)) {
            last if $cp > $d_lim;
            $dfs->($idx + 1, $d * $cp);
            last if $count >= $limit_count;
            last if $cp > $q_lim;
            $cp *= $q;
        }
    };
    $dfs->(0, 1);
    undef $dfs;

    return \@new;
}

# ---------------------------------------------------------------------------
# Greedy selection of the prime sets S_- / S_+ (with exponent caps) for one (t, w) class
# ---------------------------------------------------------------------------

sub phi_bits ($q, $e) {
    return 0                                              if $e <= 0;
    return log($q - 1) / LOG2 + ($e - 1) * log($q) / LOG2 if $q > 2;
    return $e - 1;
}

sub greedy_select ($items, $max_bits) {
    return undef if !$items || @$items < 2;

    my ($t, $w) = @{$items->[0]}[2, 3];
    my $e2 = max($t, $w);

    my @reqs;
    for my $it (@$items) {
        my @r;
        push @r,    ["o$_->[0]", $_->[0], $_->[1]] for @{$it->[4]};
        push @r,    ["w$_->[0]", $_->[0], $_->[1]] for @{$it->[5]};
        push @reqs, \@r;
    }

    my (%allow, %side_of);
    my $bits = 1 + phi_bits(2, $e2);
    my $best;

    for my $iter (1 .. 400) {
        my ($enabled, %gain) = (0);
        for my $i (0 .. $#$items) {
            my $it = $items->[$i];
            next if $side_of{$it->[0]};
            my $r = $reqs[$i];
            my @miss;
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

        if ($enabled >= 2) {
            my $margin = $enabled - $bits;
            if (!$best || $margin > $best->{margin}) {
                $best = {
                         margin  => $margin,
                         n       => $enabled,
                         bits    => $bits,
                         allow   => {%allow},
                         side_of => {%side_of},
                        };
            }
        }
        last if $bits > $max_bits;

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
                if (!defined $bscore || $s > $bscore) {
                    ($bkey, $be, $bscore, $bq) = ($key, $e, $s, $q);
                }
            }
        }
        last if !defined $bkey;

        my $cur = $allow{$bkey} // 0;
        $bits += phi_bits($bq, $be) - phi_bits($bq, $cur);
        $allow{$bkey} = $be;
        $side_of{$bq} = substr($bkey, 0, 1);
    }

    return undef if !$best;

    my ($best_allow, $best_side) = ($best->{allow}, $best->{side_of});
    my @pool;
  ITEM: for my $i (0 .. $#$items) {
        my $it = $items->[$i];
        next if $best_side->{$it->[0]};
        for my $q (@{$reqs[$i]}) {
            my ($key, $qq, $e) = @$q;
            next ITEM if ($best_allow->{$key} // 0) < $e;
            next ITEM if exists $best_side->{$qq} && $best_side->{$qq} ne substr($key, 0, 1);
        }
        push @pool, $it;
    }
    return undef if @pool < 2;

    my (%used, @list);
    for my $it (@pool) {
        $used{"o$_->[0]"} = max($used{"o$_->[0]"} // 0, $_->[1]) for @{$it->[4]};
        $used{"w$_->[0]"} = max($used{"w$_->[0]"} // 0, $_->[1]) for @{$it->[5]};
    }
    $bits = 1 + phi_bits(2, $e2);
    for my $key (sort keys %used) {
        my $q = 0 + substr($key, 1);
        push @list, [$q, substr($key, 0, 1), $used{$key}];
        $bits += phi_bits($q, $used{$key});
    }

    return {
            list   => \@list,
            pool   => \@pool,
            bits   => $bits,
            n      => scalar(@pool),
            margin => scalar(@pool) - $bits,
            t      => $t,
            w      => $w,
           };
}

# ---------------------------------------------------------------------------
# The group: residues modulo coprime blocks
# ---------------------------------------------------------------------------

sub build_group ($sel) {
    my @pool = @{$sel->{pool}};
    return undef if @pool < 2;

    my ($t, $w) = ($sel->{t}, $sel->{w});

    my @pp;
    for my $x (@{$sel->{list}}) {
        my ($q, $side, $e) = @$x;
        return undef if $e * log($q) >= 61 * LOG2;
        my $qe = $q**$e;
        return undef if $qe >= divint(MAX_BLK, 2);
        push @pp, [$qe, $side eq 'o' ? 1 : $qe - 1];
    }
    my $e2 = max($t, $w);
    if ($e2 >= 1) {
        my $qe = 2**$e2;
        push @pp, [$qe, ($t >= $w) ? 1 : $qe - 1];
    }
    return undef if !@pp;

    my @blocks;
    for my $x (sort { $b->[0] <=> $a->[0] } @pp) {
        my $placed = 0;
        my $limit  = divint(MAX_BLK, $x->[0]);
        for my $b (@blocks) {
            if ($b->{mod} <= $limit) {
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

sub mitm_solve ($grp, $kmax, $indices) {
    my @idx = @$indices;
    my $n   = @idx;
    return undef if $n < 2;

    my $nb   = scalar(@{$grp->{mods}});
    my @mods = @{$grp->{mods}};
    my @rows = @{$grp->{rows}}[@idx];

    my $k = int($n / 2);
    $k = $kmax if $k > $kmax;
    my $k2 = $n - $k;
    $k2 = $kmax if $k2 > $kmax;

    my @left_rows  = @rows[0 .. $k - 1];
    my @right_rows = @rows[$n - $k2 .. $n - 1];

    my $check = sub ($m1, $m2) {
        my @chosen = ((grep { $m1 & (1 << $_) } 0 .. $k - 1), (map { $n - $k2 + $_ } grep { $m2 & (1 << $_) } 0 .. $k2 - 1),);
        return @chosen >= 2 ? \@chosen : undef;
    };

    my %H;
    keys(%H) = 1 << $k;
    my $found;

    if ($nb == 1) {
        my $mod  = $mods[0];
        my $targ = $grp->{target}[0];
        my @lres = map { $_->[0][0] } @left_rows;
        my @linv = map { $_->[1][0] } @left_rows;
        my @lpar = map { $_->[2] } @left_rows;

        my $cur  = 1;
        my $par  = 0;
        my $mask = 0;
        $H{2} = 0;

        my $lim1 = 1 << $k;
        for (my $s = 1 ; $s < $lim1 ; ++$s) {
            my $lsb = $s & -$s;
            my $bit = ($lsb & 0xFFFF) ? $TZ16[$lsb & 0xFFFF] : 16 + $TZ16[$lsb >> 16];
            if ($mask & $lsb) {
                $mask ^= $lsb;
                $cur = mulmod($cur, $linv[$bit], $mod);
            }
            else {
                $mask |= $lsb;
                $cur = mulmod($cur, $lres[$bit], $mod);
            }
            $par ^= $lpar[$bit];
            my $key = ($cur << 1) | $par;
            $H{$key} = $mask if !exists $H{$key} || ($H{$key} & ($H{$key} - 1)) == 0;
        }

        my @rres = map { $_->[0][0] } @right_rows;
        my @rinv = map { $_->[1][0] } @right_rows;
        my @rpar = map { $_->[2] } @right_rows;

        my $u = $targ;
        $par  = 1;
        $mask = 0;

        my $k0 = ($u << 1) | $par;
        if (exists $H{$k0}) {
            $found = $check->($H{$k0}, 0);
        }

        my $lim2 = 1 << $k2;
        for (my $s = 1 ; !$found && $s < $lim2 ; ++$s) {
            my $lsb = $s & -$s;
            my $bit = ($lsb & 0xFFFF) ? $TZ16[$lsb & 0xFFFF] : 16 + $TZ16[$lsb >> 16];
            if ($mask & $lsb) {
                $mask ^= $lsb;
                $u = mulmod($u, $rres[$bit], $mod);
            }
            else {
                $mask |= $lsb;
                $u = mulmod($u, $rinv[$bit], $mod);
            }
            $par ^= $rpar[$bit];
            my $key = ($u << 1) | $par;
            if (exists $H{$key}) {
                $found = $check->($H{$key}, $mask);
            }
        }
    }
    else {
        my @cur  = (1) x $nb;
        my $par  = 0;
        my $mask = 0;
        $H{pack('Q*C', @cur, $par)} = 0;

        my $lim1 = 1 << $k;
        for (my $s = 1 ; $s < $lim1 ; ++$s) {
            my $lsb = $s & -$s;
            my $bit = ($lsb & 0xFFFF) ? $TZ16[$lsb & 0xFFFF] : 16 + $TZ16[$lsb >> 16];
            my $row = $left_rows[$bit];
            if ($mask & $lsb) {
                $mask ^= $lsb;
                $cur[$_] = mulmod($cur[$_], $row->[1][$_], $mods[$_]) for 0 .. $nb - 1;
            }
            else {
                $mask |= $lsb;
                $cur[$_] = mulmod($cur[$_], $row->[0][$_], $mods[$_]) for 0 .. $nb - 1;
            }
            $par ^= $row->[2];
            my $key = pack('Q*C', @cur, $par);
            $H{$key} = $mask if !exists $H{$key} || ($H{$key} & ($H{$key} - 1)) == 0;
        }

        my @u = @{$grp->{target}};
        $par  = 1;
        $mask = 0;

        my $k0 = pack('Q*C', @u, $par);
        if (exists $H{$k0}) {
            $found = $check->($H{$k0}, 0);
        }

        my $lim2 = 1 << $k2;
        for (my $s = 1 ; !$found && $s < $lim2 ; ++$s) {
            my $lsb = $s & -$s;
            my $bit = ($lsb & 0xFFFF) ? $TZ16[$lsb & 0xFFFF] : 16 + $TZ16[$lsb >> 16];
            my $row = $right_rows[$bit];
            if ($mask & $lsb) {
                $mask ^= $lsb;
                $u[$_] = mulmod($u[$_], $row->[0][$_], $mods[$_]) for 0 .. $nb - 1;
            }
            else {
                $mask |= $lsb;
                $u[$_] = mulmod($u[$_], $row->[1][$_], $mods[$_]) for 0 .. $nb - 1;
            }
            $par ^= $row->[2];
            my $key = pack('Q*C', @u, $par);
            if (exists $H{$key}) {
                $found = $check->($H{$key}, $mask);
            }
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
        return 0 if $p < 7 || $p == $last;
        return 0 if !is_prime($p);
        $last = $p;
        Rmpz_set_str($t, "$p", 10);
        Rmpz_mul($N, $N, $t);
    }

    my $ns = Rmpz_get_str($N, 10);
    return 0 if kronecker(5, $ns) != -1;
    return 0 if !is_strong_pseudoprime($ns, 2);
    return 0 if !is_strong_lucas_pseudoprime($ns);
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
        my ($a, $b) = (0, 1);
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

    # 2. meet in the middle finds planted solutions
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
                if (!defined invmod($r, $m)) { $r = ($p % $m) + 1 }
                push @r, $r;
                push @i, invmod($r, $m);
            }
            push @rows, [\@r, \@i, ($p & 1) ? int(rand(2)) : 0, $p];
        }
        my @pick = (shuffle(0 .. 17))[0 .. 4];
        my $par  = 0;
        $par ^= $rows[$_][2] for @pick;
        $rows[$pick[0]][2] ^= 1 if $par == 0;
        my @target;
        for my $j (0 .. $#mods) {
            my $v = 1;
            $v = mulmod($v, $rows[$_][0][$j], $mods[$j]) for @pick;
            push @target, $v;
        }
        my $grp = {mods => \@mods, target => \@target, rows => \@rows};
        my $res = mitm_solve($grp, 12, [0 .. 17]);
        if (!$res) { $planted = 0; next }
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
    my $it_all = scan_range(7, 400000, 60);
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
                for (1 .. $e) {
                    last if $w % $q;
                    my $c = divint($w, $q);
                    last if lucasumod(1, -1, $c, $it->[0]) != 0;
                    $w = $c;
                }
            }
            Rmpz_set_str($tq, "$o", 10);
            Rmpz_lcm($Lm, $Lm, $tq);
            Rmpz_set_str($tq, "$w", 10);
            Rmpz_lcm($Lp, $Lp, $tq);
        }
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

    # 4. verification rejects ordinary composites, single-test pseudoprimes, and repeated factors
    $ok->(!scalar(verify_bpsw_counterexample([7,  11])), 'verify: 77 is not a BPSW pseudoprime');
    $ok->(!scalar(verify_bpsw_counterexample([23, 89])), 'verify: 2047 (spsp2 only) rejected');
    $ok->(!scalar(verify_bpsw_counterexample([17, 19])), 'verify: 323 (slpsp only) rejected');
    $ok->(!scalar(verify_bpsw_counterexample([7,  7])),  'verify: repeated factor rejected');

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
    my $Y = $OPT{smooth};
    my (@items, %seen);
    my $lo               = 7;
    my $X                = $OPT{start};
    my $round            = 0;
    my $best_margin_ever = -1e9;

    logmsg("smooth=$Y start=$X growth=$OPT{growth} gate=$OPT{gate} kmax=$OPT{kmax}");

    while (1) {
        ++$round;

        # ---- 1. extend the prime scan ---------------------------------------------------
        if ($lo <= $OPT{max_scan}) {
            my $hi  = $X > $OPT{max_scan} ? $OPT{max_scan} : $X;
            my $new = scan_range($lo, $hi, $Y);
            for my $it (@$new) {
                next if $seen{$it->[0]}++;
                push @items, $it;
            }
            logmsg(sprintf("round %d: scanned (%d, %d]: +%d primes, pool of candidates %d", $round, $lo - 1, $hi, scalar(@$new), scalar(@items)));
            $lo = $hi + 1;
            $X  = int($X * $OPT{growth});
        }
        else {
            $Y = int($Y * 1.5);
            logmsg("scan limit reached, raising --smooth to $Y and rescanning");
            @items = ();
            %seen  = ();
            $lo    = 7;
            $X     = $OPT{start};
            next;
        }

        # ---- 2. selection per (t, w) class ---------------------------------------------
        my %by;
        push @{$by{"$_->[2],$_->[3]"}}, $_ for @items;

        my @cands;
        for my $key (sort keys %by) {
            my $cl = $by{$key};
            next if @$cl < 2;
            my $sel = greedy_select($cl, 120);
            next if !$sel;
            push @cands, [$key, $sel];
        }

        # ---- 3. large type I primes for the best classes ---------------------------------
        if ($OPT{ext} > 0) {
            for my $c (sort { $b->[1]{margin} <=> $a->[1]{margin} } @cands) {
                last if $c->[1]{margin} < -40;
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

if ($OPT{max_scan} =~ /^2\s*(?:\^|\*\*)\s*(\d+)$/) {
    die "--max-scan exponent must be <= 62\n" if $1 > 62;
    $OPT{max_scan} = 1 << $1;
}

if ($OPT{help}) {
    open(my $fh, '<', $0) or exit 0;
    while (<$fh>) {
        last                if /^# How the search works/;
        print substr($_, 2) if /^# Usage/ .. 1 and /^#/;
    }
    exit 0;
}

$::T0 = time();

exit(selftest() ? 1 : 0) if $OPT{selftest};

die "--kmax must be between 8 and 26\n" if $OPT{kmax} < 8 || $OPT{kmax} > 26;
die "--growth must be > 1\n"            if $OPT{growth} <= 1;

search_continuously();
