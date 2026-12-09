#!/usr/bin/perl

# Find integers m in [A, B] (or the least m >= 1) such that a_i*m + b_i is prime for all i = 1..k.
#
#   1. CRT Wheel:  Combines admissible residues S_p = {r mod p : p \nmid a_i*r + b_i} of the most
#                  selective primes (ranked by log(p/|S_p|) / log(|S_p|)) into sorted residues mod M.
#   2. Tables:     Packs the next primes into byte lookup tables of period Q <= 128 MB.
#   3. Test:       Checks survivors with is_prime(), largest form first.
#
# Uses native 64-bit integers below 2^61 and promotes A, B, M, R, and forms together to Math::GMPz
# (constructed via strings so 32-bit C long on 64-bit Windows LLP64 never truncates 64-bit Perl IVs).

use utf8;
use 5.036;
use ntheory    qw(primes nth_prime gcd invmod vecprod is_prime);
use Math::GMPz qw(Rmpz_fdiv_ui);
use Test::More tests => 51;

use constant {
              NATIVE      => 1 << 61,
              MAX_WHEEL   => 1 << 24,
              TABLE_BYTES => 1 << 27,
              MAX_TABLES  => 8,
             };

sub Z    ($n)     { ref $n                      ? $n                   : Math::GMPz->new("$n") }
sub norm ($n)     { (ref $n || length($n) > 18) ? Z($n)                : $n + 0 }
sub umod ($n, $p) { ref $n                      ? Rmpz_fdiv_ui($n, $p) : $n % $p }

sub lower_bound ($R, $x) {
    my ($lo, $hi) = (0, scalar @$R);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        $R->[$mid] < $x ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

sub new_sieve ($forms) {
    my @pool;
    for my $p (@{primes(nth_prime(@$forms + 64))}) {
        my %bad = map {
            my $a = umod($_->[0], $p);
            $a ? ((($p - umod($_->[1], $p)) * invmod($a, $p)) % $p => 1) : ()
        } @$forms;
        my @S = grep { !$bad{$_} } 0 .. $p - 1;
        next if @S == $p;
        my $score = @S == 0 ? 2e9 : @S == 1 ? 1e9 - $p : log($p / @S) / log(@S);
        push @pool, [$p, \@S, $score];
    }
    return {pool => [sort { $b->[2] <=> $a->[2] } @pool], n => 0, M => 1, R => [0], tab => {}};
}

sub grow_wheel ($st, $W) {
    my $pool = $st->{pool};
    while ($st->{n} < @$pool) {
        my ($p, $S) = @{$pool->[$st->{n}]};
        my ($M, $R, $s) = (@$st{qw(M R)}, scalar @$S);
        last if @$R * $s > MAX_WHEEL;
        last
          if (ref $M || ref $W || $M > (1 << 30) || $W > (1 << 30))
          ? Z($M) * ($s * $p * 3) >= Z($W) * (($p - $s) * 10)
          : $M * $s * $p * 3 >= $W * ($p - $s) * 10;

        if (!ref $M && $M > NATIVE / $p) {
            $M  = Z($M);
            @$R = map { Z($_) } @$R;
        }

        # CRT lift: x = r + M*t lies in S_p (mod p) for t == (s - r)/M (mod p); bucketing by t keeps R sorted
        my $Minv  = invmod(umod($M, $p), $p);
        my @sigma = map { $_ * $Minv % $p } @$S;
        my @Mt    = map { $M * $_ } 0 .. $p - 1;
        my @T     = map {
            my $rho = $_;
            [map { ($_ - $rho) % $p } @sigma]
        } 0 .. $p - 1;
        my @rho    = map { umod($_, $p) * $Minv % $p } @$R;
        my @bucket = map { [] } 1 .. $p;

        my $i = 0;
        for my $r (@$R) {
            push @{$bucket[$_]}, $r + $Mt[$_] for @{$T[$rho[$i++]]};
        }

        @$st{qw(R M tab)} = ([map { @$_ } @bucket], $M * $p, {});
        $st->{n}++;
    }
}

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
    my $big =
         ref $m
      || (grep { ref $_->[0] || ref $_->[1] } @$terms)
      || abs($m) > (1 << 30)
      || (grep { abs($_->[0]) > (1 << 30) || abs($_->[1]) > (1 << 60) } @$terms);
    $m = Z($m) if $big;
    for my $t (@$terms) {
        my $v = $big ? Z($t->[0]) * $m + Z($t->[1]) : $t->[0] * $m + $t->[1];
        return 0 unless is_prime($v);
    }
    return 1;
}

sub linear_form_primes_in_range ($A, $B, $terms, $first = 0) {
    ($A, $B) = (norm($A), norm($B));
    return [] if (ref $A || ref $B ? Z($A) > Z($B) : $A > $B) || !@$terms;

    my @terms = map { [norm($_->[0]), norm($_->[1])] } @$terms;
    my @forms;
    for my $t (@terms) {
        my ($a, $b) = @$t;
        if ($a == 0) {
            return [] unless is_prime($b);
            next;
        }
        my $g = norm(gcd($a, $b));
        if ($g > 1) {    # g | a*m + b: prime only if a*m + b == g
            my ($aa, $bb, $gg) = (ref $a || ref $b || ref $g) ? (Z($a), Z($b), Z($g)) : ($a, $b, $g);
            return [] if ($gg - $bb) % $aa;
            my $m0 = ($gg - $bb) / $aa;
            my $in = (ref $A || ref $B || ref $m0) ? (Z($A) <= Z($m0) && Z($m0) <= Z($B)) : ($A <= $m0 && $m0 <= $B);
            return ($in && all_prime($m0, \@terms)) ? [$m0] : [];
        }
        push @forms, $t;
    }
    return $first ? [$A] : [$A .. $B] unless @forms;

    state $key = '';
    state $st  = '';
    my $k = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($key, $st) = ($k, new_sieve(\@forms)) if $k ne $key;

    my $W =
      (ref $A || ref $B || abs($A) > (1 << 60) || abs($B) > (1 << 60))
      ? Z($B) - Z($A) + 1
      : $B - $A + 1;
    grow_wheel($st, $W);
    my ($M, $R, $pool) = @$st{qw(M R pool)};

    my (@tab, @Q);
    my @used = @{$pool}[0 .. $st->{n} - 1];
    if (!ref $M) {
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

    my $big = (grep { ref $_ } $M, $A, $B, map { @$_ } @forms) ? 1 : 0;
    if (!$big) {
        my ($am, $bm, $mm) = (0, 0, abs($A) > abs($B) ? abs($A) : abs($B));
        for my $f (@forms) {
            $am = abs($f->[0]) if abs($f->[0]) > $am;
            $bm = abs($f->[1]) if abs($f->[1]) > $bm;
        }
        $big = ($am > 0 && $mm >= NATIVE / $am) || $am * $mm + $bm >= NATIVE;
    }
    if ($big) {
        ($A, $B, $M) = (Z($A), Z($B), Z($M));
        $R     = [map { Z($_) } @$R];
        @forms = map { [Z($_->[0]), Z($_->[1])] } @forms;
    }

    my @F     = sort { abs($b->[0]) <=> abs($a->[0]) || abs($b->[1]) <=> abs($a->[1]) } @forms;
    my $chain = join ' && ', map { "is_prime(\$F[$_][0]*\$m+\$F[$_][1])" } 0 .. $#F;
    my $test  = eval "sub (\$m) { $chain }" // die $@;

    # Exceptions: a sieved prime p may itself equal a*m + b
    my %exc;
    for my $g (@used) {
        my $p = $g->[0];
        for my $f (@forms) {
            my ($a, $b) = @$f;
            next if ($p - $b) % $a;
            my $m = ($p - $b) / $a;
            $exc{$m} = $m if $m >= $A && $m <= $B;
        }
    }
    my @sol = grep { $test->($_) } values %exc;

    my @q;
    my $lookups = join "\n", map {
        my $rm = $big ? "umod(\$r, $Q[$_])" : '$r';
        "vec(\$tab[$_], (\$q[$_] + $rm) % $Q[$_], 8) or next;"
    } 0 .. $#tab;
    my $scan = eval <<"CODE" // die $@;
    sub (\$lo, \$hi, \$base) {
        for my \$r (\@\$R[\$lo .. \$hi - 1]) {
            $lookups
            my \$m = \$base + \$r;
            $chain or next;
            push \@sol, \$m;
            return 1 if \$first;
        }
        return 0;
    }
CODE

    my $rem = $A % $M;
    $rem += $M if $rem < 0;
    for (my $base = $A - $rem ; @$R && $base <= $B ; $base += $M) {
        my $lo = $base < $A      ? lower_bound($R, $A - $base)     : 0;
        my $hi = $B - $base < $M ? lower_bound($R, $B - $base + 1) : scalar(@$R);
        @q = map { umod($base, $_) } @Q;
        last if $scan->($lo, $hi, $base) && $first;
    }

    my %seen;
    my @out = sort { $a <=> $b } grep { !$seen{$_}++ } @sol;
    return $first ? [grep { defined } $out[0]] : \@out;
}

sub find_first ($forms) {
    my ($A, $B) = (1, 1 << 10);
    while (1) {
        my $sol = linear_form_primes_in_range($A, $B, $forms, 1);
        return $sol->[0] if @$sol;
        ($A, $B) = ($B + 1, 2 * $B);
    }
}

sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [$multiple * $_, $alpha] } 1 .. $n]);
}

sub brute ($A, $B, $terms) {
    my @terms = map { [norm($_->[0]), norm($_->[1])] } @$terms;
    my ($m, $end, @sol) = (norm($A), norm($B));
    ($m, $end) = (Z($m), Z($end)) if ref $m || ref $end;
    my $step = ref $m ? Z(1) : 1;
    for (; $m <= $end ; $m += $step) {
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

for my $n (3 .. 9) {
    my $v     = $n > 4 ? $n - 4 : 0;                                                        # 2^v | m: substitute m = 2^v * m', which also helps the wheel
    my $terms = [map { [$_ * (1 << $v), 1] } (6, 12, map { 9 * (1 << $_) } 1 .. $n - 2)];
    say "a($n) = ", Z(find_first($terms)) * (1 << $v);
}

say "\n=> Smallest number k such that r*k + 1 is prime for all r = 1 to n";

for my $n (1 .. 11) {
    say "a($n) = ", f($n, 1, 1);
}
