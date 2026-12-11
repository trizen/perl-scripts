#!/usr/bin/perl

# Find the integers m in [A, B] (or the least m >= 1) for which all the linear forms
#
#   a_1*m + b_1,  a_2*m + b_2,  ...,  a_k*m + b_k
#
# are simultaneously prime (Dickson's conjecture / Schinzel's Hypothesis H).
#
# Method:
#   A prime p divides a_i*m + b_i only when m == -b_i/a_i (mod p).  The residues of m (mod p)
#   that avoid all k of these classes form the set S_p, of density |S_p|/p.
#
#   1. Wheel:   the CRT product of the sets S_p of the most selective primes gives all the
#               admissible residues r (mod M), M = prod(p), in sorted order; only m = base + r is visited.
#   2. Tables:  the next most selective primes are packed (Q = prod(p) <= 128 MB) into byte tables,
#               so that one lookup `table[m mod Q]` filters a whole group of primes at once.
#   3. Test:    the few survivors are tested with is_prime(), the largest form first.
#
#   Primes are ranked by selectivity log(p/|S_p|) / log(|S_p|): bits filtered per bit of wheel growth.
#   Wheel and tables adapt to the size of the range (M ~ range/|S_p|, table <= 5 * candidates), so
#   they only grow while that pays for itself.  The wheel is kept between calls with the same forms,
#   which makes find_first() (doubling ranges) free of any rebuilding.
#
#   Uses Math::Prime::Util (ntheory) arbitrary-precision integer functions (native 64-bit IVs/UVs
#   when values fit in 64 bits, automatically promoted to decimal strings beyond 64 bits).
#
# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

use utf8;
use 5.036;
use ntheory 0.74 qw(:all);
use Test::More   tests => 51;

use Math::GMPz;
prime_set_config(bigint => 'Math::GMPz');

use constant {
    MAX_WHEEL   => 1 << 24,
    TABLE_BYTES => 1 << 27,
    MAX_TABLES  => 32,
};

# Index of the first element >= x in the sorted array R
sub lower_bound ($R, $x) {
    my ($lo, $hi) = (0, scalar @$R);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        cmpint($R->[$mid], $x) < 0 ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

# Sieve state of a set of forms (coprime a, b; a != 0): the primes p, with their admissible
# residues S_p, most selective first, and the wheel (M, R) built so far from the first n of them.
sub new_sieve ($forms) {
    my @pool;
    for my $p (@{primes(nth_prime(@$forms + 64))}) {
        my %bad = map {
            my $a = modint($_->[0], $p);
            $a ? (mulmod(submod(0, modint($_->[1], $p), $p), invmod($a, $p), $p) => 1) : ()
        } @$forms;
        my @S = grep { !$bad{$_} } 0 .. $p - 1;
        next if @S == $p;
        my $score = @S == 0 ? 2e9 : @S == 1 ? 1e9 - $p : log($p / @S) / log(@S);
        push @pool, [$p, \@S, $score];
    }
    return {pool => [sort { $b->[2] <=> $a->[2] } @pool], n => 0, M => 1, R => [0], tab => {}};
}

# Extend the wheel with the next prime p while that pays off: the new M * |S_p| residues
# have to cost less than the candidates they remove from a range of width W.
sub grow_wheel ($st, $W) {
    my $pool = $st->{pool};
    while ($st->{n} < @$pool) {
        my ($p, $S) = @{$pool->[$st->{n}]};
        my ($M, $R, $s) = (@$st{qw(M R)}, scalar @$S);
        last if @$R * $s > MAX_WHEEL;
        last if cmpint(mulint($M, $s * $p * 3), mulint($W, ($p - $s) * 10)) >= 0;

        # CRT lift: x = r + M*t lies in S_p (mod p) for t == (s - r)/M (mod p); bucketing by t keeps R sorted
        my $Minv   = invmod(modint($M, $p), $p);
        my @sigma  = map { mulmod($_, $Minv, $p) } @$S;
        my @Mt     = map { mulint($M, $_) } 0 .. $p - 1;
        my @T      = map { my $rho = $_; [map { submod($_, $rho, $p) } @sigma] } 0 .. $p - 1;
        my @bucket = map { [] } 1 .. $p;

        for my $r (@$R) {
            my $rho = mulmod(modint($r, $p), $Minv, $p);
            push @{$bucket[$_]}, addint($r, $Mt[$_]) for @{$T[$rho]};
        }

        @$st{qw(R M tab)} = ([map { @$_ } @bucket], mulint($M, $p), {});
        $st->{n}++;
    }
}

# Byte table of period Q = prod(p): 1 iff (i mod p) is in S_p for every prime p of the group.
sub make_table ($group) {
    my $Q   = vecprod(map { $_->[0] } @$group);
    my $tab = "\1" x $Q;
    for my $g (@$group) {
        my ($p, $S) = @$g;
        my $pat = "\0" x $p;
        substr($pat, $_, 1, "\1") for @$S;
        $tab &.= $pat x ($Q / $p);
    }
    return [$Q, $tab];
}

sub all_prime ($m, $terms) {
    for my $t (@$terms) {
        return 0 unless is_prime(muladdint($t->[0], $m, $t->[1]));
    }
    return 1;
}

sub linear_form_primes_in_range ($A, $B, $terms, $first = 0) {
    ($A, $B) = (addint($A, 0), addint($B, 0));
    return [] if cmpint($A, $B) > 0 || !@$terms;

    my @terms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$terms;
    my @forms;
    for my $t (@terms) {
        my ($a, $b) = @$t;
        if (cmpint($a, 0) == 0) {
            return [] unless is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if (cmpint($g, 1) > 0) {    # g | a*m + b: prime only if a*m + b == g
            my ($m0, $rem) = divrem(subint($g, $b), $a);
            return [] if cmpint($rem, 0) != 0;
            my $in = cmpint($A, $m0) <= 0 && cmpint($m0, $B) <= 0;
            return ($in && all_prime($m0, \@terms)) ? [$m0] : [];
        }
        push @forms, $t;
    }
    if (!@forms) {
        return [$A] if $first;
        my @all;
        for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            push @all, $m;
        }
        return \@all;
    }

    state $key = '';
    state $st  = '';
    my $k = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($key, $st) = ($k, new_sieve(\@forms)) if $k ne $key;

    my $W = addint(subint($B, $A), 1);
    grow_wheel($st, $W);
    my ($M, $R, $pool) = @$st{qw(M R pool)};
    my $small_M = cmpint($M, 1 << 61) <= 0;

    my (@tab, @Q);
    my @used = @{$pool}[0 .. $st->{n} - 1];
    if ($small_M) {
        my $cand = (0 + "$W") * @$R / $M;
        my $i    = $st->{n};
        while ($i < @$pool && @tab < MAX_TABLES) {
            my $Qmax = $cand * 5 > TABLE_BYTES ? TABLE_BYTES : $cand * 5;
            my ($Qg, $pass, @group) = (1, 1);
            while ($i < @$pool && $Qg * $pool->[$i][0] <= $Qmax) {
                my $g = $pool->[$i++];
                push @group, $g;
                $Qg   *= $g->[0];
                $pass *= @{$g->[1]} / $g->[0];
            }
            last if !@group || $pass > 0.9;
            my $t = $st->{tab}{join ',', map { $_->[0] } @group} //= make_table(\@group);
            push @Q,    $t->[0];
            push @tab,  $t->[1];
            push @used, @group;
            $cand *= $pass;
        }
    }

    my @F     = sort { cmpint(absint($b->[0]), absint($a->[0])) || cmpint(absint($b->[1]), absint($a->[1])) } @forms;
    my $chain = join ' && ', map { "is_prime(muladdint(\$F[$_][0], \$m, \$F[$_][1]))" } 0 .. $#F;
    my $test  = eval "sub (\$m) { $chain }" // die $@;

    # Exceptions: a sieved prime p may itself equal a*m + b
    my %exc;
    for my $g (@used) {
        my $p = $g->[0];
        for my $f (@forms) {
            my ($a, $b) = @$f;
            my ($m, $r) = divrem(subint($p, $b), $a);
            next if cmpint($r, 0) != 0;
            $exc{$m} = $m if cmpint($m, $A) >= 0 && cmpint($m, $B) <= 0;
        }
    }
    my @sol = grep { $test->($_) } values %exc;

    my @q;
    my $lookups = join "\n", map {
        my $rm = $small_M ? '$r' : "modint(\$r, $Q[$_])";
        "vec(\$tab[$_], (\$q[$_] + $rm) % $Q[$_], 8) or next;"
    } 0 .. $#tab;
    my $scan = eval <<"CODE" // die $@;
    sub (\$lo, \$hi, \$base) {
        for my \$r (\@\$R[\$lo .. \$hi - 1]) {
            $lookups
            my \$m = addint(\$base, \$r);
            $chain or next;
            push \@sol, \$m;
            return 1 if \$first;
        }
        return 0;
    }
CODE

    my $rem = modint($A, $M);
    for (my $base = subint($A, $rem) ; @$R && cmpint($base, $B) <= 0 ; $base = addint($base, $M)) {
        my $lo = cmpint($base,             $A) < 0 ? lower_bound($R, subint($A, $base))            : 0;
        my $hi = cmpint(subint($B, $base), $M) < 0 ? lower_bound($R, addint(subint($B, $base), 1)) : scalar(@$R);
        @q = map { modint($base, $_) } @Q;
        last if $scan->($lo, $hi, $base) && $first;
    }

    my %seen;
    my @out = sort { cmpint($a, $b) } grep { !$seen{$_}++ } @sol;
    return $first ? [grep { defined } $out[0]] : \@out;
}

sub find_first ($forms) {
    my ($A, $B) = (1, 1 << 10);
    while (1) {
        my $sol = linear_form_primes_in_range($A, $B, $forms, 1);
        return $sol->[0] if @$sol;
        ($A, $B) = (addint($B, 1), mulint(2, $B));
    }
}

sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [mulint($multiple, $_), $alpha] } 1 .. $n]);
}

sub brute ($A, $B, $terms) {
    my @sol;
    for (my $m = addint($A, 0) ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
        push @sol, $m if all_prime($m, $terms);
    }
    return \@sol;
}

is_deeply(linear_form_primes_in_range(1, 41, [[1, 41]]),                                           [2, 6, 12, 18, 20, 26, 30, 32, 38]);
is_deeply(linear_form_primes_in_range(1, 50, [[1, 1]]),                                            [1, 2, 4, 6, 10, 12, 16, 18, 22, 28, 30, 36, 40, 42, 46]);
is_deeply(linear_form_primes_in_range(1, 100, [[1, 1], [2, 1]]),                                   [1, 2, 6, 18, 30, 36, 78, 96]);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, 1], [2, 1], [3, 1]]),                          [2, 6, 36, 210, 270, 306, 330, 336, 600, 726]);
is_deeply(linear_form_primes_in_range(1, 10000, [[1, 1], [2, 1], [3, 1], [4, 1]]),                 [330, 1530, 3060, 4260, 4950, 6840]);
is_deeply(linear_form_primes_in_range(1, 12000, [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]),         [10830]);
is_deeply(linear_form_primes_in_range(9538620, 9993270, [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]), [9538620, 9780870, 9783060, 9993270]);
is_deeply(linear_form_primes_in_range(9538620 + 1, 9993270, [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]), [9780870, 9783060, 9993270]);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, -1], [2, -1], [3, -1]]),           [4, 6, 24, 30, 84, 90, 174, 234, 240, 294, 420, 660, 954]);
is_deeply(linear_form_primes_in_range(1, 10000, [[1, -1], [2, -1], [3, -1], [4, -1]]), [6, 90, 1410, 1890]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, -1], [4, -1], [6, -1]]),            [2, 3, 12, 15, 42, 45, 87, 117, 120, 147, 210, 330, 477]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, 1], [4, 3], [8, 7]]),               [2, 5, 20, 44, 89, 179, 254, 359]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, -1], [4, -1], [8, -1]]),            [3, 6, 21, 45, 90, 180, 255, 360]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, -1], [4, -1], [8, -1], [16, -1]]),  [3, 45, 90, 180, 255]);
is_deeply(linear_form_primes_in_range(1, 500, [[17, 1], [23, 5]]),                     [18, 24, 66, 126, 186, 216, 378, 384, 426]);
#<<<
is_deeply(linear_form_primes_in_range(1, 500, [[17, 4], [15, -8], [19, 2]]), [5, 9, 11, 65, 75, 105, 125, 159, 191, 221, 231, 291, 341, 369, 419, 461, 471, 479]);
is_deeply(linear_form_primes_in_range(1, 500, [[17, 4], [15, +8], [19, 2]]), [5, 11, 45, 65, 105, 159, 161, 189, 221, 275, 291, 299, 431, 479]);
#>>>

# Edge-case regression tests (large negative offset, constant forms, non-coprime forms)
is_deeply(linear_form_primes_in_range(1_000_000, 1_000_010, [[1, -1_000_000]]), [1_000_002, 1_000_003, 1_000_005, 1_000_007]);
is_deeply(linear_form_primes_in_range(600, 603, [[0, 2]]),                      [600, 601, 602, 603]);
is_deeply(linear_form_primes_in_range(600, 603, [[0, 4]]),                      []);
is_deeply(linear_form_primes_in_range(-5, 5, [[2, 4], [1, 2]]),                 []);
is_deeply(linear_form_primes_in_range(-5, 5, [[2, 4], [1, 3]]),                 [-1]);
is_deeply([map { f($_, 1,  +1) } 1 .. 8], [1, 1, 2, 330,  10830, 25410,  512820,  512820]);                                                          # A088250
is_deeply([map { f($_, 1,  -1) } 1 .. 8], [3, 3, 4, 6,    6,     154770, 2894220, 2894220]);                                                         # A088651
is_deeply([map { f($_, 9,  +1) } 1 .. 8], [2, 2, 4, 170,  9860,  23450,  56980,   56980]);                                                           # A372238
is_deeply([map { f($_, 2,  -1) } 1 .. 8], [2, 2, 2, 3,    3,     77385,  1447110, 1447110]);                                                         # A124492
is_deeply([map { f($_, 2,  +1) } 1 .. 8], [1, 1, 1, 165,  5415,  12705,  256410,  256410]);                                                          # A071576
is_deeply([map { f($_, $_, +1) } 1 .. 8], [1, 1, 2, 765,  2166,  4235,   73260,   2780085]);
is_deeply([map { f($_, $_, -1) } 1 .. 8], [3, 2, 2, 3225, 18,    25795,  413460,  7505190]);
is_deeply([map { f($_, $_, -13) } 1 .. 6],                               [15, 8, 6, 15, 24, 2800]);
is_deeply([map { f($_, $_, +13) } 1 .. 6],                               [4, 12, 10, 90, 18, 40705]);
is_deeply([map { f($_, $_, -23) } 1 .. 6],                               [25, 13, 10, 255, 6, 5]);
is_deeply([map { f($_, $_, +23) } 1 .. 6],                               [6, 9, 10, 60, 48, 13300]);
is_deeply([map { f($_, 1, +23) } 1 .. 6],                                [6, 18, 30, 210, 240, 79800]);
is_deeply([map { f($_, 1, -23) } 1 .. 8],                                [25, 26, 30, 30, 30, 30, 142380, 1319010]);
is_deeply([map { f($_, 1, +101) } 1 .. 6],                               [2, 6, 96, 180, 3990, 1683990]);
is_deeply([map { f($_, 1, -101) } 1 .. 6],                               [103, 104, 104, 240, 3630, 78540]);
is_deeply(linear_form_primes_in_range(1, 1e3, [[2, 1], [4, 1], [6, 1]]), [1, 3, 18, 105, 135, 153, 165, 168, 300, 363, 585, 618, 648, 765, 828]);    # A124408
is_deeply(linear_form_primes_in_range(1, 1e4, [[2, 1], [4, 1], [6, 1], [8, 1]]),          [165, 765, 1530, 2130, 2475, 3420, 5415, 7695, 9060]);     # A124409
is_deeply(linear_form_primes_in_range(1, 1e5, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1]]), [5415, 12705, 13020, 44370, 82950, 98280]);                # A124410
is_deeply(linear_form_primes_in_range(1, 1e6, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1], [12, 1]]), [12705, 13020, 105525, 256410, 966840]);          # A124411

# Edge cases: a sieve prime that is a form value, impossible residues, huge values (> 2^64)
is_deeply(linear_form_primes_in_range(1, 100, [[1, 0], [1, 1]]), [2]);
is_deeply(linear_form_primes_in_range(1,   100, [[1,  0], [1,  2], [1, 6]]), brute( 1,  100, [[1,  0], [1,  2], [1, 6]]));
is_deeply(linear_form_primes_in_range(-50, 50,  [[-3, 7], [2, -1], [5, 4]]), brute(-50, 50,  [[-3, 7], [2, -1], [5, 4]]));

# large offsets: the values a*m + b exceed 2^64, then m itself does
{
    my $T1 = [[6, "340282366920938463463374607431768211457"], [12, "340282366920938463463374607431768211457"]];
    my $T2 = [[1, 1], [2, 1], [6, 1], [8, 1]];
    my $T3 = [[2, "1000000000000000000000000000057"], [4, 1], [6, 5]];
    my $T4 = [map { [$_ * 1_000_000_007, 1] } 1 .. 4];
    my $A  = "1000000000000000000000000000000";
    my $B  = addint($A, 3000);
    my $E  = "18446744073709551616";                                                                              # 2^64

    is_deeply(linear_form_primes_in_range(1,  2000,             $T1),              brute(1,  2000,             $T1));
    is_deeply(linear_form_primes_in_range(1,  5000,             $T4),              brute(1,  5000,             $T4));
    is_deeply(linear_form_primes_in_range($A, $B,               [[1, 1], [1, 3]]), brute($A, $B,               [[1, 1], [1, 3]]));
    is_deeply(linear_form_primes_in_range($A, $B,               $T2),              brute($A, $B,               $T2));
    is_deeply(linear_form_primes_in_range($E, addint($E, 2000), $T3),              brute($E, addint($E, 2000), $T3));
}

# 12 forms: the wheel modulus exceeds 2^40 and the table cascade is used
is(f(10, 1, 1), 434491727670);
is(f(11, 1, 1), 1893245380950);

say "\n=> The least Chernick's \"universal form\" Carmichael number with n prime factors";

for my $n (3 .. 9) {
    my $v     = $n > 4 ? $n - 4 : 0;    # 2^v | m: substitute m = 2^v * m', which also helps the wheel
    my $terms = [map { [mulint($_, powint(2, $v)), 1] } (6, 12, map { mulint(9, powint(2, $_)) } 1 .. $n - 2)];
    say "a($n) = ", mulint(find_first($terms), powint(2, $v));
}

say "\n=> Smallest number k such that r*k + 1 is prime for all r = 1 to n";

for my $n (1 .. 11) {
    say "a($n) = ", f($n, 1, 1);
}
