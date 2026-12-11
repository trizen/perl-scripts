#!/usr/bin/perl

# Find the integers m in [A, B] (or the least m >= 1) for which all the linear forms
#
#   a_1*m + b_1,  a_2*m + b_2,  ...,  a_k*m + b_k
#
# are simultaneously prime (Dickson's conjecture / Schinzel's Hypothesis H).
#
# Method:
#   A prime p divides a_i*m + b_i only when m == -b_i/a_i (mod p).  The residues of m (mod p)
#   that avoid all k of these classes form the admissible set S_p of density |S_p|/p.
#
#   1. Wheel:   the CRT product of S_p for the most selective primes gives all admissible
#               residues r (mod M), M = prod(p), in sorted order; only m = base + r is visited.
#   2. Tables:  the next most selective primes are grouped (Q = prod(p) <= 2^27) into bit tables of
#               Q/8 bytes, so one lookup `table[m mod Q]` filters a whole group of primes at once.
#   3. Test:    a compiled closure unrolls table lookups and tests native forms directly with
#               is_prime() (smallest forms first), pre-filtering multi-precision forms via
#               muladdint() + is_prob_prime() before exact is_prime().
#
#   Primes are ranked by selectivity log(p/|S_p|) / log(|S_p|): bits filtered per bit of wheel growth.
#   Wheel and tables adapt to the range width W, and the wheel is cached across calls with the same
#   forms so find_first() (doubling ranges) reuses it without rebuilding.
#
# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

use utf8;
use 5.036;
use ntheory qw(:all);
use Test::More tests => 51;

use constant {
              NATIVE     => 1 << 61,    # below this, native arithmetic cannot overflow 64-bit signed IVs
              MAX_WHEEL  => 1 << 23,    # maximum number of wheel residues
              TABLE_SIZE => 1 << 27,    # maximum period Q of one sieve table (stored as Q/8 bytes)
              MAX_TABLES => 8,
             };

# Index of the first element >= x in the sorted array R.
sub lower_bound ($R, $x) {
    my ($lo, $hi) = (0, scalar @$R);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        cmpint($R->[$mid], $x) < 0 ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

# True iff a*m + b is prime for every [a, b] in $forms (pre-filtered by BPSW, smallest forms first).
sub is_solution ($m, $forms) {
    my @vals;
    for my $f (@$forms) {
        my $v = muladdint($f->[0], $m, $f->[1]);
        return 0 if !is_prob_prime($v);
        push @vals, $v;
    }
    for my $v (@vals) {
        return 0 if !is_prime($v);
    }
    return 1;
}

# Sieve state for a set of coprime forms: primes p with their admissible residues S_p (most
# selective first), and the CRT wheel (M, R) built so far from the first n primes.
sub new_sieve ($forms) {
    my @pool;
    for my $p (@{primes(nth_prime(@$forms + 80))}) {
        my @bad;
        for my $f (@$forms) {
            my $am = modint($f->[0], $p) or next;
            $bad[mulmod(subint($p, modint($f->[1], $p)), invmod($am, $p), $p)] = 1;    # m == -b/a (mod p)
        }
        my @S = grep { !$bad[$_] } 0 .. $p - 1;
        my $s = @S;
        next if $s == $p;
        push @pool, [$p, \@S, $s == 0 ? 2e9 : $s == 1 ? 1e9 - $p : log($p / $s) / log($s)];
    }
    return {pool => [sort { $b->[2] <=> $a->[2] } @pool], n => 0, M => 1, R => [0], tab => {}};
}

# Extend the wheel with the next prime p while the candidates removed outweigh the wheel growth.
sub grow_wheel ($st, $W) {
    my $pool = $st->{pool};
    while ($st->{n} < @$pool && @{$st->{R}}) {
        my ($p, $S) = @{$pool->[$st->{n}]};
        my ($M, $R, $s) = (@$st{qw(M R)}, scalar @$S);
        last
          if @$R * $s > MAX_WHEEL
          || cmpint(mulint(mulint($M, $s), $p * 3), mulint($W, ($p - $s) * 10)) >= 0;

        # CRT: x = r + M*t lies in S_p (mod p) iff t == (s - r)/M == sigma_s - rho_r (mod p).
        # Bucketing by t in 0..p-1 yields the lifted residues x = r + M*t already in sorted order.
        my $Minv  = invmod(modint($M, $p), $p);
        my @sigma = map { mulmod($_, $Minv, $p) } @$S;
        my @Mt    = map { mulint($M, $_) } 0 .. $p - 1;
        my @T     = map {
            my $rho = $_;
            [map { modint(subint($_, $rho), $p) } @sigma]
        } 0 .. $p - 1;
        my @bucket = map { [] } 1 .. $p;

        for my $r (@$R) {
            my $rho = mulmod(modint($r, $p), $Minv, $p);
            push @{$bucket[$_]}, addint($r, $Mt[$_]) for @{$T[$rho]};
        }

        $st->{R} = [map { @$_ } @bucket];
        $st->{M} = mulint($M, $p);
        $st->{n}++;
        $st->{tab} = {};
    }
}

# Bit table of period Q = prod(p): bit i is set iff (i mod p) lies in S_p for every p in $group.
sub make_table ($group) {
    my $Q = vecprod(map { $_->[0] } @$group);
    my $tab;
    for my $g (@$group) {
        my ($p, $S) = @$g;
        my $pattern = "\0" x $p;
        substr($pattern, $_, 1, "\1") for @$S;
        my $t = $pattern x divint($Q, $p);
        $tab = defined $tab ? ($tab &. $t) : $t;
    }
    return [$Q, pack('b*', $tab)];
}

# Group the next most selective primes into bit-sieve tables while table size <= 5 * candidates.
sub build_tables ($st, $W) {
    my ($M, $R, $pool, $n) = @$st{qw(M R pool n)};
    my @used = @{$pool}[0 .. $n - 1];
    return ([], [], \@used) if !@$R;

    my $cand = (0 + "$W") * @$R / (0 + "$M");
    my (@Q, @tab);

    for (my $i = $n ; $i < @$pool && @tab < MAX_TABLES ;) {
        my $Qmax = $cand * 5;
        $Qmax = TABLE_SIZE if $Qmax > TABLE_SIZE;
        my @group;
        my ($Qg, $pass) = (1, 1);
        while ($i < @$pool && $Qg * $pool->[$i][0] <= $Qmax) {
            my $g = $pool->[$i++];
            push @group, $g;
            $Qg = mulint($Qg, $g->[0]);
            $pass *= @{$g->[1]} / $g->[0];
        }
        last if !@group || $pass > 0.9;
        my $t = ($st->{tab}{join ',', map { $_->[0] } @group} //= make_table(\@group));
        push @Q,    $t->[0];
        push @tab,  $t->[1];
        push @used, @group;
        $cand *= $pass;
    }
    return (\@Q, \@tab, \@used);
}

# Sorted list of integers m in [A, B] such that a*m + b is prime for every [a, b] in $terms.
# When $first is true, returns at most the least such m.
sub linear_form_primes_in_range ($A, $B, $terms, $first = 0) {
    ($A, $B) = (addint($A, 0), addint($B, 0));
    return [] if cmpint($A, $B) > 0 || !@$terms;

    my @terms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$terms;
    my @forms;
    for my $t (@terms) {
        my ($a, $b) = @$t;
        if (cmpint($a, 0) == 0) {    # constant form: b must itself be prime
            return [] if !is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if (cmpint($g, 1) > 0) {     # g | a*m + b: prime only if a*m + b == g, fixing m
            my ($m0, $rem) = divrem(subint($g, $b), $a);
            return [] if cmpint($rem, 0) != 0;
            return (cmpint($A, $m0) <= 0 && cmpint($m0, $B) <= 0 && is_solution($m0, \@terms)) ? [$m0] : [];
        }
        push @forms, $t;
    }

    if (!@forms) {    # no form depends on m: every m in [A, B] qualifies
        my @all;
        for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            push @all, $m;
            last if $first;
        }
        return \@all;
    }

    state $key = '';
    state $st;
    my $k = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($key, $st) = ($k, new_sieve(\@forms)) if $k ne $key;

    my $W = addint(subint($B, $A), 1);
    grow_wheel($st, $W);
    my ($M, $R) = @$st{qw(M R)};
    my ($Q, $tab, $used) = build_tables($st, $W);

    # Partition forms into native (guaranteed < 2^61) and multi-precision, smallest first.
    my $rnative = cmpint($M, NATIVE) < 0;
    my $mnative = $rnative && cmpint(absint($A), NATIVE) < 0 && cmpint(absint($B), NATIVE) < 0;
    my $mmax    = $mnative ? (cmpint(absint($A), absint($B)) > 0 ? absint($A) : absint($B)) : 0;
    my (@native, @big);
    for my $f (@forms) {
        my ($a, $b) = @$f;
        if (   $mnative
            && cmpint(absint($a), NATIVE) < 0
            && cmpint(absint($b), NATIVE) < 0
            && ($mmax == 0 || absint($a) <= divint(NATIVE - 1 - absint($b), $mmax))) {
            push @native, $f;
        }
        else {
            push @big, $f;
        }
    }
    my $by_size = sub { cmpint(absint($a->[0]), absint($b->[0])) || cmpint(absint($a->[1]), absint($b->[1])) };
    @native = sort $by_size @native;
    @big    = sort $by_size @big;
    @forms  = (@native, @big);

    my @checks = map { "is_prime($_->[0]*\$m+($_->[1]))" } @native;
    push @checks, map { "is_prob_prime(muladdint(\$big[$_][0], \$m, \$big[$_][1]))" } 0 .. $#big;
    my $chain = join ' && ', @checks;
    my $test  = eval "sub (\$m) { $chain }" // die $@;

    # A sieve prime p may itself be the value of a form: m = (p - b)/a is omitted from the wheel.
    my %exc;
    for my $g (@$used) {
        my $p = $g->[0];
        for my $f (@forms) {
            my ($m, $rem) = divrem(subint($p, $f->[1]), $f->[0]);
            next if cmpint($rem, 0) != 0;
            $exc{$m} = $m if cmpint($m, $A) >= 0 && cmpint($m, $B) <= 0;
        }
    }
    my @sol = grep { $test->($_) } values %exc;

    # Scan each wheel period, filtering residues via unrolled bit-table lookups before testing.
    my @tab = @$tab;
    my @q;
    my $lookups = join "\n            ",
      map { "vec(\$tab[$_], (\$q[$_] + " . ($rnative ? "\$r" : "modint(\$r, $Q->[$_])") . ") % $Q->[$_], 1) or next;" } 0 .. $#tab;
    my $m_expr = $mnative ? '$base + $r' : 'addint($base, $r)';
    my $scan   = eval <<"CODE" // die $@;
    sub (\$lo, \$hi, \$base) {
        for my \$r (\@\$R[\$lo .. \$hi - 1]) {
            $lookups
            my \$m = $m_expr;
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
        @q = map { modint($base, $_) } @$Q;
        last if $scan->($lo, $hi, $base) && $first;
    }

    my %seen;
    my @out = sort { cmpint($a, $b) } grep { !$seen{$_}++ } @sol;
    return $first ? (@out ? [$out[0]] : []) : \@out;
}

# Least m >= 1 such that all linear forms are prime (the range doubles; the wheel is reused).
sub find_first ($forms) {
    my ($A, $B) = (1, 1 << 10);
    while (1) {
        my $sol = linear_form_primes_in_range($A, $B, $forms, 1);
        return $sol->[0] if @$sol;
        ($A, $B) = (addint($B, 1), mulint(2, $B));
    }
}

# Least k >= 1 such that (multiple*r)*k + alpha is prime for all r = 1..n.
sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [mulint($multiple, $_), $alpha] } 1 .. $n]);
}

# Reference brute-force implementation for tests.
sub brute ($A, $B, $terms) {
    my @terms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$terms;
    my ($m, $end, @sol) = (addint($A, 0), addint($B, 0));
    while (cmpint($m, $end) <= 0) {
        push @sol, $m if is_solution($m, \@terms);
        $m = addint($m, 1);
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

# Edge cases: a sieve prime that is a form value, impossible residues, multi-precision integers
is_deeply(linear_form_primes_in_range(1, 100, [[1, 0], [1, 1]]), [2]);
is_deeply(linear_form_primes_in_range(1,   100, [[1,  0], [1,  2], [1, 6]]), brute( 1,  100, [[1,  0], [1,  2], [1, 6]]));
is_deeply(linear_form_primes_in_range(-50, 50,  [[-3, 7], [2, -1], [5, 4]]), brute(-50, 50,  [[-3, 7], [2, -1], [5, 4]]));

# Large offsets: the values a*m + b exceed 2^64, then m itself does
{
    my $T1 = [[6, "340282366920938463463374607431768211457"], [12, "340282366920938463463374607431768211457"]];
    my $T2 = [[1, 1], [2, 1], [6, 1], [8, 1]];
    my $T3 = [[2, "1000000000000000000000000000057"], [4, 1], [6, 5]];
    my $T4 = [map { [mulint($_, 1_000_000_007), 1] } 1 .. 4];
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

foreach my $n (3 .. 9) {
    my $v     = $n > 4 ? $n - 4 : 0;                                                              # 2^v | m: substitute m = 2^v * m', which also helps the wheel
    my $scale = 1 << $v;
    my $terms = [map { [mulint($_, $scale), 1] } (6, 12, map { mulint(9, 1 << $_) } 1 .. $n - 2)];
    say "a($n) = ", mulint(find_first($terms), $scale);
}

say "\n=> Smallest number k such that r*k + 1 is prime for all r = 1 to n";

foreach my $n (1 .. 11) {
    say "a($n) = ", f($n, 1, 1);
}
