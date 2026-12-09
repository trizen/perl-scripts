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
#   Integers are native while everything stays below 2^61 and Math::GMPz otherwise: m, the forms,
#   M and the wheel residues are all exact, and M is never limited to 64 bits.
#
# Memory: wheel <= 16M residues (~1.1 GB while it is being built), <= 8 tables of <= 128 MB: under 3 GB.
#
# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

use utf8;
use 5.036;
use ntheory    qw(:all);
use Math::GMPz qw(Rmpz_fdiv_ui);
use Test::More tests => 51;

use constant {
              NATIVE      => 1 << 61,    # above this, native integers are replaced by Math::GMPz
              MAX_WHEEL   => 1 << 24,    # maximum number of wheel residues
              TABLE_BYTES => 1 << 27,    # maximum size of one sieve table
              MAX_TABLES  => 8,
             };

# On 64-bit Windows (LLP64), Perl IV/UV is 64-bit while GMP's C long/ulong is 32-bit;
# always construct Math::GMPz from strings so 64-bit native integers are never truncated.
sub gmpz ($n) { ref $n eq 'Math::GMPz'      ? $n                    : Math::GMPz->new("$n") }
sub norm ($n) { (ref $n or length($n) > 18) ? Math::GMPz->new("$n") : $n + 0 }

sub umod ($n, $p) {
    return $n % $p unless ref $n;
    return $p < 4294967296 ? Rmpz_fdiv_ui($n, $p) : modint($n, $p);
}

# index of the first element >= x in the sorted array R
sub lower_bound ($R, $x) {
    $x = 0 + "$x" if ref $x && @$R && !ref $R->[0];
    my ($lo, $hi) = (0, scalar @$R);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        $R->[$mid] < $x ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

# Sieve state of a set of forms (coprime a, b; a != 0): the primes p, with their admissible
# residues S_p, most selective first, and the wheel (M, R) built so far from the first n of them.
sub new_sieve ($forms) {
    my @pool;
    foreach my $p (@{primes(nth_prime(@$forms + 64))}) {
        my %bad;
        foreach my $f (@$forms) {
            my $am = umod($f->[0], $p) or next;
            $bad{(($p - umod($f->[1], $p)) * invmod($am, $p)) % $p} = 1;    # m == -b/a (mod p)
        }
        my @S = grep { !$bad{$_} } 0 .. $p - 1;
        my $s = @S;
        next if $s == $p;
        push @pool, [$p, \@S, $s == 0 ? 2e9 : $s == 1 ? 1e9 - $p : log($p / $s) / log($s)];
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
        if (ref $M || ref $W || $M > (1 << 30) || $W > (1 << 30)) {
            last if gmpz($M) * gmpz($s * $p * 3) >= gmpz($W) * gmpz(($p - $s) * 10);
        }
        else {
            last if $M * $s * $p * 3 >= $W * ($p - $s) * 10;
        }

        my $big = ref $M || $M > NATIVE / $p;
        if ($big and !ref $M) {
            $M  = Math::GMPz->new("$M");
            @$R = map { Math::GMPz->new("$_") } @$R;
        }

        # CRT: x = r + M*t is in S_p (mod p) for t == (s - r)/M == sigma_s - rho_r (mod p).
        # Residues are bucketed by t, which yields the new wheel already sorted (x = r + M*t, r < M).
        my $Minv  = invmod(umod($M, $p), $p);
        my @sigma = map { $_ * $Minv % $p } @$S;
        my @Mt    = map { $M * $_ } 0 .. $p - 1;
        my @T     = map {
            my $rho = $_;
            [map { ($_ - $rho) % $p } @sigma]
        } 0 .. $p - 1;
        my @rho    = $big ? (map { Rmpz_fdiv_ui($_, $p) * $Minv % $p } @$R) : (map { $_ % $p * $Minv % $p } @$R);
        my @bucket = map { [] } 1 .. $p;

        my $i = 0;
        foreach my $r (@$R) {
            push @{$bucket[$_]}, $r + $Mt[$_] for @{$T[$rho[$i++]]};
        }

        $st->{R} = [map { @$_ } @bucket];
        $st->{M} = $M * $p;
        $st->{n}++;
        $st->{tab} = {};
    }
}

# Byte table of period Q = prod(p): 1 iff (i mod p) is in S_p for every prime p of the group.
sub make_table ($group) {
    my $Q = vecprod(map { $_->[0] } @$group);
    my $tab;
    foreach my $g (@$group) {
        my ($p, $S) = @$g;
        my $pattern = "\0" x $p;
        substr($pattern, $_, 1, "\1") for @$S;
        my $t = $pattern x ($Q / $p);
        $tab = defined $tab ? ($tab &. $t) : $t;
    }
    return [$Q, $tab];
}

sub all_prime ($m, $terms) {
    my $big =
         ref $m
      || (grep { ref $_->[0] || ref $_->[1] } @$terms)
      || abs($m) > (1 << 30)
      || (grep { abs($_->[0]) > (1 << 30) || abs($_->[1]) > (1 << 60) } @$terms);
    $m = gmpz($m) if $big;
    foreach my $t (@$terms) {
        my $v = $big ? gmpz($t->[0]) * $m + gmpz($t->[1]) : $t->[0] * $m + $t->[1];
        return 0 if !is_prime($v);
    }
    return 1;
}

# Sorted list of the m in [A, B] with a*m + b prime for every [a, b] in $terms.
# With $first true, the list has only the least such m (or none).
sub linear_form_primes_in_range ($A, $B, $terms, $first = 0) {
    ($A, $B) = (norm($A), norm($B));
    my $ab_big = ref $A || ref $B;
    return [] if ($ab_big ? gmpz($A) > gmpz($B) : $A > $B) || !@$terms;

    my @terms = map { [norm($_->[0]), norm($_->[1])] } @$terms;
    my @forms;
    foreach my $t (@terms) {
        my ($a, $b) = @$t;
        if ($a == 0) {    # constant form
            return [] if !is_prime($b);
            next;
        }
        my $g = norm(gcd($a, $b));
        if ($g > 1) {     # g | a*m + b: prime only if it equals g, which fixes m
            my $f_big = ref $a || ref $b || ref $g;
            my ($aa, $bb, $gg) = $f_big ? (gmpz($a), gmpz($b), gmpz($g)) : ($a, $b, $g);
            return [] if ($gg - $bb) % $aa;
            my $m0 = ($gg - $bb) / $aa;
            my $in_range =
                ($ab_big || ref $m0)
              ? (gmpz($A) <= gmpz($m0) && gmpz($m0) <= gmpz($B))
              : ($A <= $m0 && $m0 <= $B);
            return ($in_range && all_prime($m0, \@terms)) ? [$m0] : [];
        }
        push @forms, $t;
    }
    return [$A .. $B] unless @forms;

    state $key = '';
    state $st;
    my $k = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($key, $st) = ($k, new_sieve(\@forms)) if $k ne $key;

    my $W =
      ($ab_big || abs($A) > (1 << 60) || abs($B) > (1 << 60))
      ? gmpz($B) - gmpz($A) + 1
      : $B - $A + 1;
    grow_wheel($st, $W);
    my ($M, $R, $pool) = @$st{qw(M R pool)};

    # Tables for the next most selective primes, as long as their size is within 5 * candidates.
    my (@tab, @Q, @used);
    @used = @{$pool}[0 .. $st->{n} - 1];
    if (!ref $M) {
        my $cand = (0 + "$W") * @$R / $M;
        my $i    = $st->{n};
        while ($i < @$pool and @tab < MAX_TABLES) {
            my $Qmax = $cand * 5;
            $Qmax = TABLE_BYTES if $Qmax > TABLE_BYTES;
            my @group;
            my ($Qg, $pass) = (1, 1);
            while ($i < @$pool and $Qg * $pool->[$i][0] <= $Qmax) {
                my $g = $pool->[$i++];
                push @group, $g;
                $Qg   *= $g->[0];
                $pass *= @{$g->[1]} / $g->[0];
            }
            last if !@group || $pass > 0.9;
            my $t = ($st->{tab}{join ',', map { $_->[0] } @group} //= make_table(\@group));
            push @Q,    $t->[0];
            push @tab,  $t->[1];
            push @used, @group;
            $cand *= $pass;
        }
    }

    # native integers if every form value fits, Math::GMPz otherwise
    my $big = (grep { ref $_ } $M, $A, $B, map { @$_ } @forms) ? 1 : 0;
    if (!$big) {
        my ($am, $bm, $mm) = (0, 0, abs($A) > abs($B) ? abs($A) : abs($B));
        foreach my $f (@forms) {
            $am = abs($f->[0]) if abs($f->[0]) > $am;
            $bm = abs($f->[1]) if abs($f->[1]) > $bm;
        }
        $big = ($am > 0 && $mm >= NATIVE / $am) || $am * $mm + $bm >= NATIVE;
    }
    if ($big) {
        ($A, $B) = (Math::GMPz->new("$A"), Math::GMPz->new("$B"));
        @forms = map {
            [map { Math::GMPz->new("$_") } @$_]
        } @forms;
    }

    # is_prime(a_1*m + b_1) && ... && is_prime(a_k*m + b_k), largest form first
    my @F     = sort { abs($b->[0]) <=> abs($a->[0]) || abs($b->[1]) <=> abs($a->[1]) } @forms;
    my $chain = join ' && ', map { 'is_prime(' . ($big ? "\$F[$_][0]*\$m+\$F[$_][1]" : "$F[$_][0]*\$m+$F[$_][1]") . ')' } 0 .. $#F;
    my $test  = eval "sub (\$m) { $chain }" // die $@;

    # a sieve prime p may itself be the value of a form: m = (p - b)/a is not in the wheel
    my %exc;
    foreach my $g (@used) {
        my $p = $g->[0];
        foreach my $f (@forms) {
            my ($a, $b) = @$f;
            next if ($p - $b) % $a;
            my $m = ($p - $b) / $a;
            $exc{$m} = $m if $m >= $A && $m <= $B;
        }
    }
    my @sol = grep { $test->($_) } values %exc;

    # scan(): the wheel residues r of one period, rejected by the tables, then tested
    my @q;
    my $r_term  = ($big && !ref $M) ? 'Math::GMPz->new("$r")' : '$r';
    my $lookups = join "\n", map { "vec(\$tab[$_], (\$q[$_] + \$r) % $Q[$_], 8) or next;" } 0 .. $#tab;
    my $scan    = eval <<"CODE" // die $@;
    sub (\$lo, \$hi, \$base) {
        foreach my \$r (\@\$R[\$lo .. \$hi - 1]) {
            $lookups
            my \$m = \$base + $r_term;
            $chain or next;
            push \@sol, \$m;
            return 1 if \$first;
        }
        return 0;
    }
CODE

    my $M_step = $big ? gmpz($M) : $M;
    my $rem    = $A % $M_step;
    $rem += $M_step if $rem < 0;
    for (my $base = $A - $rem ; @$R && $base <= $B ; $base += $M_step) {
        my $lo = $base < $A           ? lower_bound($R, $A - $base)     : 0;
        my $hi = $B - $base < $M_step ? lower_bound($R, $B - $base + 1) : scalar(@$R);
        @q = map { umod($base, $_) } @Q;
        last if $scan->($lo, $hi, $base) && $first;
    }

    my %seen;
    my @out = sort { $a <=> $b } grep { !$seen{$_}++ } @sol;
    return $first ? [grep { defined } $out[0]] : \@out;
}

# The least m >= 1 such that all the forms are prime (the range doubles, the wheel is reused).
sub find_first ($forms) {
    my ($A, $B) = (1, 1 << 10);
    while (1) {
        my $sol = linear_form_primes_in_range($A, $B, $forms, 1);
        return $sol->[0] if @$sol;
        ($A, $B) = ($B + 1, 2 * $B);
    }
}

# Least k such that (multiple*r)*k + alpha is prime for all r = 1..n
sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [$multiple * $_, $alpha] } 1 .. $n]);
}

# Reference implementation, for the tests
sub brute ($A, $B, $terms) {
    my @terms = map { [norm($_->[0]), norm($_->[1])] } @$terms;
    my ($m, @sol) = (norm($A));
    for (my $end = norm($B) ; $m <= $end ; $m = $m + 1) {
        push @sol, $m if all_prime($m, \@terms);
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

# Edge cases: a sieve prime that is a form value, impossible residues, huge values (Math::GMPz)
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
    my $B  = Math::GMPz->new($A) + 3000;
    my $E  = "18446744073709551616";                                                                              # 2^64

    is_deeply([map { "$_" } @{linear_form_primes_in_range(1,  2000, $T1)}],              [map { "$_" } @{brute(1,                   2000, $T1)}]);
    is_deeply([map { "$_" } @{linear_form_primes_in_range(1,  5000, $T4)}],              [map { "$_" } @{brute(1,                   5000, $T4)}]);
    is_deeply([map { "$_" } @{linear_form_primes_in_range($A, $B,   [[1, 1], [1, 3]])}], [map { "$_" } @{brute(Math::GMPz->new($A), $B,   [[1, 1], [1, 3]])}]);
    is_deeply([map { "$_" } @{linear_form_primes_in_range($A, $B,   $T2)}],              [map { "$_" } @{brute(Math::GMPz->new($A), $B,   $T2)}]);
    is_deeply([map { "$_" } @{linear_form_primes_in_range($E, Math::GMPz->new($E) + 2000, $T3)}],
              [map { "$_" } @{brute(Math::GMPz->new($E), Math::GMPz->new($E) + 2000, $T3)}]);
}

# 12 forms: the wheel modulus exceeds 2^40 and the table cascade is used
is(f(10, 1, 1), 434491727670);
is(f(11, 1, 1), 1893245380950);

say "\n=> The least Chernick's \"universal form\" Carmichael number with n prime factors";

foreach my $n (3 .. 9) {
    my $v     = $n > 4 ? $n - 4 : 0;                                                        # 2^v | m: substitute m = 2^v * m', which also helps the wheel
    my $terms = [map { [$_ * (1 << $v), 1] } (6, 12, map { 9 * (1 << $_) } 1 .. $n - 2)];
    say "a($n) = ", gmpz(find_first($terms)) * (1 << $v);
}

say "\n=> Smallest number k such that r*k + 1 is prime for all r = 1 to n";

foreach my $n (1 .. 11) {
    say "a($n) = ", f($n, 1, 1);
}
