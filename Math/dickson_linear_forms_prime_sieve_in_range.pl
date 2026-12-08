#!/usr/bin/perl

# Sieve for linear forms primes of the form `a_1*m + b_1`, `a_2*m + b_2`, ..., `a_k*m + b_k`.

# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

use utf8;
use 5.036;
use ntheory qw(:all);
use Test::More tests => 41;

sub build_crt_sieve ($A, $B, $terms) {
    my $target_M     = (1 + rootint($B - $A + 1, 5))**4;
    my $max_residues = 1_000_000;
    my $max_IV       = ~0 >> 1;

    my $M        = 1;
    my @residues = (0);
    my @primes;

    for (my $p = 2 ; $M <= $target_M ; $p = next_prime($p)) {
        my @bad;
        foreach my $t (@$terms) {
            my $am = $t->[0] % $p;
            next if $am == 0;    # gcd(a, b) == 1 guarantees p !| b
            $bad[((-$t->[1] % $p) * invmod($am, $p)) % $p] = 1;
        }

        my @S_p = grep { !$bad[$_] } 0 .. $p - 1;
        return (0, [], []) unless @S_p;
        next if @S_p == $p;

        last if @residues * @S_p > $max_residues || $M > divint($max_IV, $p);

        my $Minv = invmod($M, $p);
        @residues = map {
            my $r  = $_;
            my $rp = $r % $p;
            map { ((($_ - $rp) * $Minv) % $p) * $M + $r } @S_p;
        } @residues;

        $M *= $p;
        push @primes, $p;
    }

    return ($M, [sort { $a <=> $b } @residues], \@primes);
}

sub is_all_prime ($m, $terms) {
    foreach my $t (@$terms) {
        return 0 if !is_prime($t->[0] * $m + $t->[1]);
    }
    return 1;
}

sub linear_form_primes_in_range ($A, $B, $terms) {
    return [] if $A > $B || !@$terms;

    my @active;
    foreach my $t (@$terms) {
        my ($a, $b) = @$t;
        if ($a == 0) {
            return [] if !is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if ($g > 1) {
            return [] if ($g - $b) % $a != 0;
            my $m0 = divint($g - $b, $a);
            return ($A <= $m0 && $m0 <= $B && is_all_prime($m0, $terms)) ? [$m0] : [];
        }
        push @active, [$a, $b];
    }

    return [$A .. $B] unless @active;

    # Evaluate smallest linear forms first for faster primality rejection
    @active = sort { abs($a->[0]) <=> abs($b->[0]) || abs($a->[1]) <=> abs($b->[1]) } @active;

    my ($M, $r, $primes) = build_crt_sieve($A, $B, \@active);
    return [] unless @$r;

    # Exact exception set: primes p in @$primes equal to a*m + b (skipped by the sieve)
    my %exc;
    foreach my $p (@$primes) {
        foreach my $t (@active) {
            my ($a, $b) = @$t;
            if (($p - $b) % $a == 0) {
                my $m = divint($p - $b, $a);
                $exc{$m} = 1 if $A <= $m && $m <= $B;
            }
        }
    }

    my @sol = grep { is_all_prime($_, \@active) } keys %exc;

    # Cyclic step deltas modulo M
    my @d = map { $r->[$_] - $r->[$_ - 1] } 1 .. $#$r;
    push @d, $r->[0] + $M - $r->[-1];

    # Binary search for the first admissible residue >= A
    my $rem  = modint($A, $M);
    my $base = $A - $rem;
    my ($lo, $hi) = (0, scalar(@$r));
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        $r->[$mid] < $rem ? ($lo = $mid + 1) : ($hi = $mid);
    }

    my ($j, $m) = $lo < @$r ? ($lo, $base + $r->[$lo]) : (0, $base + $M + $r->[0]);
    my $d_len = scalar(@d);

    while ($m <= $B) {
        push @sol, $m if is_all_prime($m, \@active);
        $m += $d[$j];
        $j = 0 if ++$j == $d_len;
    }

    return [sort { $a <=> $b } @sol];
}

sub find_first ($terms, $pred = sub { 1 }) {
    my ($A, $B) = (1, 2);
    while (1) {
        foreach my $m (@{linear_form_primes_in_range($A, $B, $terms)}) {
            return $m if $pred->($m);
        }
        ($A, $B) = ($B + 1, 2 * ($B + 1));
    }
}

sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [$multiple * $_, $alpha] } 1 .. $n]);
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

is_deeply([map { f($_, 1, +1) } 1 .. 8], [1, 1, 2, 330, 10830, 25410,  512820,  512820]);     # A088250
is_deeply([map { f($_, 1, -1) } 1 .. 8], [3, 3, 4, 6,   6,     154770, 2894220, 2894220]);    # A088651
is_deeply([map { f($_, 9, +1) } 1 .. 8], [2, 2, 4, 170, 9860,  23450,  56980,   56980]);      # A372238
is_deeply([map { f($_, 2, -1) } 1 .. 8], [2, 2, 2, 3,   3,     77385,  1447110, 1447110]);    # A124492
is_deeply([map { f($_, 2, +1) } 1 .. 8], [1, 1, 1, 165, 5415,  12705,  256410,  256410]);     # A071576

is_deeply([map { f($_, $_, +1) } 1 .. 8], [1, 1, 2, 765,  2166, 4235,  73260,  2780085]);
is_deeply([map { f($_, $_, -1) } 1 .. 8], [3, 2, 2, 3225, 18,   25795, 413460, 7505190]);

is_deeply([map { f($_, $_, -13) } 1 .. 6], [15, 8,  6,  15,  24, 2800]);
is_deeply([map { f($_, $_, +13) } 1 .. 6], [4,  12, 10, 90,  18, 40705]);
is_deeply([map { f($_, $_, -23) } 1 .. 6], [25, 13, 10, 255, 6,  5]);
is_deeply([map { f($_, $_, +23) } 1 .. 6], [6,  9,  10, 60,  48, 13300]);

is_deeply([map { f($_, 1, +23) } 1 .. 6], [6, 18, 30, 210, 240, 79800]);
is_deeply([map { f($_, 1, -23) } 1 .. 8], [25, 26, 30, 30, 30, 30, 142380, 1319010]);

is_deeply([map { f($_, 1, +101) } 1 .. 6], [2,   6,   96,  180, 3990, 1683990]);
is_deeply([map { f($_, 1, -101) } 1 .. 6], [103, 104, 104, 240, 3630, 78540]);

is_deeply(linear_form_primes_in_range(1, 1e3, [[2, 1], [4, 1], [6, 1]]), [1, 3, 18, 105, 135, 153, 165, 168, 300, 363, 585, 618, 648, 765, 828]);    # A124408
is_deeply(linear_form_primes_in_range(1, 1e4, [[2, 1], [4, 1], [6, 1], [8, 1]]),          [165, 765, 1530, 2130, 2475, 3420, 5415, 7695, 9060]);     # A124409
is_deeply(linear_form_primes_in_range(1, 1e5, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1]]), [5415, 12705, 13020, 44370, 82950, 98280]);                # A124410
is_deeply(linear_form_primes_in_range(1, 1e6, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1], [12, 1]]), [12705, 13020, 105525, 256410, 966840]);          # A124411

say "\n=> The least Chernick's \"universal form\" Carmichael number with n prime factors";

foreach my $n (3 .. 9) {
    my $terms = [map { [$_, 1] } (6, 12, map { 9 * (1 << $_) } 1 .. $n - 2)];
    say "a($n) = ", find_first($terms, sub ($m) { valuation($m, 2) >= $n - 4 });
}

say "\n=> Smallest number k such that r*k + 1 is prime for all r = 1 to n";

foreach my $n (1 .. 10) {
    say "a($n) = ", f($n, 1, 1);
}
