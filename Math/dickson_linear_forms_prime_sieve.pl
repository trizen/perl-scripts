#!/usr/bin/perl

# Sieve for linear forms primes of the form `a_1*m + b_1`, `a_2*m + b_2`, ..., `a_k*m + b_k`.
# Inspired by the PARI program by David A. Corneth from OEIS A372238.

# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

use 5.036;
use ntheory qw(:all);

sub is_all_prime ($m, $terms) {
    foreach my $t (@$terms) {
        return 0 if !is_prime($t->[0] * $m + $t->[1]);
    }
    return 1;
}

sub build_crt_sieve ($terms, $max_residues = 1_000_000) {
    my $max_IV   = ~0 >> 1;
    my $M        = 1;
    my @residues = (0);
    my @primes;

    for (my $p = 2 ; ; $p = next_prime($p)) {
        my @bad;
        foreach my $t (@$terms) {
            my $am = $t->[0] % $p;
            next if $am == 0;    # gcd(a, b) == 1 guarantees p !| b
            $bad[((-$t->[1] % $p) * invmod($am, $p)) % $p] = 1;
        }

        my @S_p = grep { !$bad[$_] } 0 .. $p - 1;
        next if @S_p == $p;

        if (!@S_p) {
            push @primes, $p;
            return ($M, [], \@primes);
        }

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

sub linear_form_primes ($terms, $min_m = 1) {
    my @active;
    foreach my $t (@$terms) {
        my ($a, $b) = @$t;
        if ($a == 0) {
            return undef if !is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if ($g > 1) {
            return undef if ($g - $b) % $a != 0;
            my $m0 = divint($g - $b, $a);
            return ($m0 >= $min_m && is_all_prime($m0, $terms)) ? $m0 : undef;
        }
        push @active, [$a, $b];
    }

    return $min_m unless @active;

    # Evaluate smallest linear forms first for faster primality rejection
    @active = sort { abs($a->[0]) <=> abs($b->[0]) || abs($a->[1]) <=> abs($b->[1]) } @active;

    my ($M, $r, $primes) = build_crt_sieve(\@active);

    # Exact exception set: primes p in @$primes equal to a*m + b (skipped by the sieve)
    my %exc;
    foreach my $p (@$primes) {
        foreach my $t (@active) {
            my ($a, $b) = @$t;
            if (($p - $b) % $a == 0) {
                my $m = divint($p - $b, $a);
                $exc{$m} = 1 if $m >= $min_m;
            }
        }
    }

    my $best_exc;
    foreach my $m (sort { $a <=> $b } keys %exc) {
        if (is_all_prime($m, \@active)) {
            $best_exc = $m;
            last;
        }
    }

    return $best_exc unless @$r;

    # Cyclic step deltas modulo M
    my @d = map { $r->[$_] - $r->[$_ - 1] } 1 .. $#$r;
    push @d, $r->[0] + $M - $r->[-1];

    # Binary search for the first admissible residue >= $min_m
    my $rem  = modint($min_m, $M);
    my $base = $min_m - $rem;
    my ($lo, $hi) = (0, scalar(@$r));
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        $r->[$mid] < $rem ? ($lo = $mid + 1) : ($hi = $mid);
    }

    my ($j, $m) = $lo < @$r ? ($lo, $base + $r->[$lo]) : (0, $base + $M + $r->[0]);
    my $d_len = scalar(@d);

    while (!defined($best_exc) || $m < $best_exc) {
        return $m if is_all_prime($m, \@active);
        $m += $d[$j];
        $j = 0 if ++$j == $d_len;
    }

    return $best_exc;
}

foreach my $n (1 .. 10) {
    my @terms = map { [$_, 1] } (1 .. $n);
    my $m     = linear_form_primes(\@terms);
    say "a($n) = $m";
}
