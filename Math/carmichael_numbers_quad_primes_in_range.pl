#!/usr/bin/perl

# Find all Carmichael numbers m in [A, B] (or the least Carmichael m >= 561) such that
# every linear form
#
#   a_1*m + b_1,  a_2*m + b_2,  ...,  a_k*m + b_k
#
# is simultaneously prime.
#
# Carmichael sieving improvements (Korselt's criterion: m odd, square-free, >= 3 prime
# factors, and (p - 1) | (m - 1) for every prime p | m):
#   1. Forced divisors & powers:
#        - Always enforces m == 1 (mod 2).
#        - Whenever the linear forms forbid all nonzero residues mod an odd prime p <= k + 1,
#          p | m is forced (outside exact prime exceptions a_i*m + b_i = p). The wheel lifts
#          p to p^2 with admissible residues {p, 2p, ..., (p-1)p} to enforce square-freeness,
#          and propagates every prime power q^e || (p - 1) as m == 1 (mod q^e).
#   2. Forbidden residue 1 exclusions:
#        - Whenever m == 1 (mod q) is impossible (either q | m is forced or q | (a_i + b_i)
#          with gcd(a_i, b_i) == 1), no prime r == 1 (mod q) can divide m, so 0 is removed
#          from S_r in both the wheel and bit tables (outside exceptions a_i*m + b_i = q).
#   3. Scanner filters:
#        - Inline joint Korselt checks (p | m => m == 1 (mod p - 1) and p^2 !| m) for the
#          smallest non-forced eligible primes p <= 200.
#        - Big/pair mode GCD filter against excluded primes p <= 1000 beyond the tables.
#        - Fast base-2 Fermat test (2^(m-1) == 1 mod m) and exact Korselt verification via
#          factor_exp() (deterministic even above 50 digits).
#
# Note on large ranges:
#   For c-4, c-2, c+2, c+4, this enforces c == 45 (mod 60), 9 !| c, 25 !| c, and excludes
#   every prime p == 1 (mod 3) or p == 1 (mod 5) from dividing c (leaving only primes
#   p == 17, 23, 29 (mod 30) eligible to divide c/15). While far faster than a plain
#   linear-form sieve, linearly scanning [1, 10^21]..[1, 10^24] is still infeasible; for
#   discovering new terms above 10^24 without precomputed Carmichael lists, a constructive
#   preproduct search (c = 15 * P * R with R == (15*P)^-1 mod lambda(15*P)) is required.

use utf8;
use 5.036;
use Config;
use ntheory qw(:all);
use Math::GMPz;
use Test::More;

# Detect Perl IV width (32 or 64 bits) and GMP `unsigned long` / limb width (32 bits on
# 32-bit platforms and 64-bit Windows LLP64, 64 bits on 64-bit LP64 Unix/macOS).
use constant {
              IV_BITS       => ((~0) > 0xFFFFFFFF                                                                     ? 64 : 32),
              HAS_64BIT     => ((~0) > 0xFFFFFFFF                                                                     ? 1  : 0),
              HAS_64BIT_GMP => ((($Config{longsize} // 4) >= 8 && (eval { Math::GMPz::GMP_LIMB_BITS() } // 32) >= 64) ? 1  : 0),
             };

use constant {
              NATIVE_INT_MAX           => (~0) >> 3,                                             # 2^61 - 1 (64-bit) or 2^29 - 1 (32-bit)
              NATIVE_WHEEL_MAX         => 1 << (IV_BITS - 2),                                    # 2^62 (64-bit) or 2^30 (32-bit)
              PAIR_WHEEL_MAX           => HAS_64BIT ? '324518553658426726783156020576256' : '0', # 2^108
              MAX_WHEEL_NATIVE         => HAS_64BIT ? (1 << 27)                           : (1 << 25),
              MAX_WHEEL_PAIR           => HAS_64BIT ? (1 << 26)                           : 0,
              PACK_FMT                 => HAS_64BIT ? 'Q'                                 : 'L',
              PACK_BYTES               => HAS_64BIT ? 8                                   : 4,
              PACK_SHIFT               => HAS_64BIT ? 3                                   : 2,
              MAX_TABLE_PERIOD         => 1 << 23,                                               # 1 MB bit-table ceiling
              MAX_TABLES               => 32,
              RADIX_BITS               => HAS_64BIT ? 48              : 0,
              RADIX_MASK               => HAS_64BIT ? ((1 << 48) - 1) : 0,                       # 2^48 - 1
              RADIX_STR                => '281474976710656',                                     # 2^48
              CHUNK_RESIDUES           => 65_536,
              TINY_RANGE_WIDTH         => 24,
              MAX_CACHE_STATES         => 16,
              MAX_CACHE_BYTES          => HAS_64BIT ? (1 << 30) : (1 << 27),
              MIN_CARMICHAEL           => 561,
              MAX_SPECIAL_MOD          => 1 << 20,                                               # Cap lifted q^e wheel/table modulus
              MAX_FORBIDDEN_ONE_SCAN   => 10_000,                                                # Trial-division bound for huge |a+b|
              MAX_EXCLUDED_GCD_PRIME   => 1_000,                                                 # Upper bound for excluded-prime GCD filter
              MAX_KORSELT_PRIME        => 200,                                                   # Upper bound for inline Korselt checks
              MAX_KORSELT_CHECK_PRIMES => 12,                                                    # Max primes in inline Korselt checks
             };

use constant {
              NATIVE_CHUNK_BYTES => CHUNK_RESIDUES * PACK_BYTES,
              PAIR_CHUNK_BYTES   => CHUNK_RESIDUES * 16,
             };

# First index i in the sorted packed wheel buffer where R[i] >= target.
sub lower_bound ($buf_ref, $len, $mode, $target, $mod) {
    return 0 if $len == 0 || cmpint($target, 0) <= 0;
    return $len if cmpint($target, $mod) >= 0;

    my ($lo, $hi) = (0, $len);

    if ($mode eq 'native') {
        my $target_iv = 0 + "$target";
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            unpack(PACK_FMT, substr($$buf_ref, $mid << PACK_SHIFT, PACK_BYTES)) < $target_iv
              ? ($lo = $mid + 1)
              : ($hi = $mid);
        }
    }
    else {
        my ($th,        $tl)        = divrem($target, RADIX_STR);
        my ($target_hi, $target_lo) = (0 + "$th", 0 + "$tl");
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            my ($v_hi, $v_lo) = unpack('QQ', substr($$buf_ref, $mid << 4, 16));
            ($v_hi < $target_hi || ($v_hi == $target_hi && $v_lo < $target_lo)) ? ($lo = $mid + 1) : ($hi = $mid);
        }
    }

    return $lo;
}

# Exact deterministic Carmichael verification via Korselt's criterion.
sub is_carmichael_exact ($m) {
    $m = addint($m, 0);
    return 0 if cmpint($m, MIN_CARMICHAEL) < 0 || modint($m, 2) == 0;

    # Fast Fermat pre-screen over small prime bases coprime to m.
    for my $a (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31) {
        next if modint($m, $a) == 0;
        return 0 if !is_pseudoprime($m, $a);
    }

    return 0 if !is_carmichael($m);

    # Deterministic Korselt check (protects against random-base testing for 51+ digit
    # inputs in Math::Prime::Util::GMP 0.53+).
    my $mm1 = subint($m, 1);
    my @pe  = factor_exp($m);
    return 0 if @pe < 3;
    for my $f (@pe) {
        my ($p, $e) = @$f;
        return 0 if $e != 1;
        return 0 if cmpint(modint($mm1, subint($p, 1)), 0) != 0;
    }

    return 1;
}

# Deduce forced prime divisors, forced m == 1 (mod q^e) congruences, and primes q
# where m == 1 (mod q) is impossible (forbidding every prime r == 1 (mod q) from dividing m).
sub analyze_carmichael_constraints ($forms) {
    my $k = scalar(@$forms);
    my %forced_divisors;
    my %forced_mod_pow = (2 => 1);    # Every Carmichael number is odd.
    my %forbidden_one;
    my %exc_primes = (2 => 1);

    # 1. Seed forbidden_one from primes dividing a_i*1 + b_i (with gcd(a_i, b_i) == 1).
    for my $form (@$forms) {
        my ($a, $b) = @$form;
        my $s1 = addint($a, $b);

        if (cmpint($s1, 0) == 0) {
            # Form is +/-(m - 1); for odd m >= 561 this is even and composite (only m = 3 gives 2).
            return { impossible => 1, exc_primes => { 2 => 1 } };
        }

        my $abs_s1 = absint($s1);
        next if cmpint($abs_s1, 1) <= 0;

        if (cmpint($abs_s1, '1000000000000') <= 0) {
            for my $f (factor_exp($abs_s1)) {
                my $q = 0 + "$f->[0]";
                $forbidden_one{$q} = 1;
                $exc_primes{$q}    = 1;
            }
        }
        else {
            for my $q (@{primes(2, MAX_FORBIDDEN_ONE_SCAN)}) {
                if (modint($abs_s1, $q) == 0) {
                    $forbidden_one{$q} = 1;
                    $exc_primes{$q}    = 1;
                }
            }
        }
    }

    # Check oddness conflict (e.g., m + 1 prime forbids m == 1 (mod 2), outside exception a*m+b = 2).
    if (exists $forbidden_one{2}) {
        return { impossible => 1, exc_primes => \%exc_primes };
    }

    # 2. Fixed-point propagation of forced odd prime divisors p (only possible for p <= k + 1).
    my @cand_forced = $k >= 2 ? @{primes(3, $k + 1)} : ();
    my $changed     = 1;

    while ($changed) {
        $changed = 0;

        for my $p (@cand_forced) {
            next if exists $forced_divisors{$p};

            my @forbidden;
            my $nonzero_forb = 0;
            my $zero_forb    = 0;

            for my $form (@$forms) {
                my $a = modint($form->[0], $p) or next;
                my $b = modint($form->[1], $p);
                my $r = mulmod($p - $b, invmod($a, $p), $p);
                if ($r == 0) {
                    $zero_forb = 1;
                }
                elsif (!$forbidden[$r]) {
                    $forbidden[$r] = 1;
                    $nonzero_forb++;
                }
            }

            next unless $nonzero_forb == $p - 1;

            if (!$zero_forb) {
                for my $q (keys %forbidden_one) {
                    if ($q < $p && ($p - 1) % $q == 0) {
                        $zero_forb = 1;
                        last;
                    }
                }
            }

            if ($zero_forb || exists $forced_mod_pow{$p}) {
                $exc_primes{$p} = 1;
                return { impossible => 1, exc_primes => \%exc_primes };
            }

            $forced_divisors{$p} = 1;
            $forbidden_one{$p}   = 1;    # p | m implies m != 1 (mod p).
            $exc_primes{$p}      = 1;
            $changed             = 1;

            # p | m implies m == 1 (mod q^e) for every prime power q^e || (p - 1).
            for my $f (factor_exp($p - 1)) {
                my ($q, $e) = (0 + "$f->[0]", 0 + "$f->[1]");
                if (exists $forced_divisors{$q} || exists $forbidden_one{$q}) {
                    $exc_primes{$q} = 1;
                    return { impossible => 1, exc_primes => \%exc_primes };
                }
                $forced_mod_pow{$q} = $e if ($forced_mod_pow{$q} // 0) < $e;
                $exc_primes{$q}     = 1;
            }
        }
    }

    # 3. Build special prime-power wheel/table entries (pairwise coprime by construction).
    my (@initial_ready, %special_primes);

    for my $q (sort { $a <=> $b } keys %forced_mod_pow) {
        my $e = $forced_mod_pow{$q};
        my $M = powint($q, $e);
        while ($e > 1 && cmpint($M, MAX_SPECIAL_MOD) > 0) {
            $e--;
            $M = powint($q, $e);
        }
        $M = 0 + "$M";
        $special_primes{$q} = 1;
        push @initial_ready,
          {
            p        => $M,
            prime    => $q,
            residues => [1],
            score    => 1e9 - $M,
          };
    }

    for my $p (sort { $a <=> $b } keys %forced_divisors) {
        my $use_sq = ($p <= 1024);    # 1024^2 == MAX_SPECIAL_MOD (2^20)
        my $M      = $use_sq ? $p * $p : $p;
        my $res    = $use_sq ? [map { $_ * $p } 1 .. $p - 1] : [0];
        my $cnt    = scalar(@$res);
        my $score  = $cnt == 1 ? 1e9 - $M : log($M / $cnt) / log($cnt);
        $special_primes{$p} = 1;
        push @initial_ready,
          {
            p        => $M,
            prime    => $p,
            residues => $res,
            score    => $score,
          };
    }

    @initial_ready = sort { $b->{score} <=> $a->{score} } @initial_ready;
    my @f1_sorted = sort { $a <=> $b } keys %forbidden_one;

    return {
            impossible      => 0,
            initial_ready   => \@initial_ready,
            special_primes  => \%special_primes,
            forced_divisors => \%forced_divisors,
            forbidden_one   => \@f1_sorted,
            exc_primes      => \%exc_primes,
           };
}

# Admissible residues S_p (mod p) and selectivity score for non-special prime p,
# combining linear-form exclusions and Korselt forbidden_one exclusions (r != 0 mod p).
sub prime_residues ($forms, $p, $f1_list) {
    my @forbidden;
    my $forbidden_cnt = 0;

    for my $form (@$forms) {
        my $a = modint($form->[0], $p) or next;
        my $b = modint($form->[1], $p);
        my $r = mulmod($p - $b, invmod($a, $p), $p);    # m == -b/a (mod p)
        if (!$forbidden[$r]) {
            $forbidden[$r] = 1;
            $forbidden_cnt++;
            last if $forbidden_cnt == $p;
        }
    }

    # If m != 1 (mod q) and q | (p - 1), then p cannot divide m (remove residue 0).
    if (!$forbidden[0] && @$f1_list) {
        my $pm1 = $p - 1;
        for my $q (@$f1_list) {
            last if $q >= $p;
            if ($pm1 % $q == 0) {
                $forbidden[0] = 1;
                $forbidden_cnt++;
                last;
            }
        }
    }

    return if $forbidden_cnt == 0;

    my @admissible = $forbidden_cnt == $p ? () : (grep { !$forbidden[$_] } 0 .. $p - 1);
    my $count      = scalar(@admissible);
    my $score      = $count == 0 ? 2e9 : $count == 1 ? 1e9 - $p : log($p / $count) / log($count);

    return {
            p        => $p,
            prime    => $p,
            residues => \@admissible,
            score    => $score,
           };
}

# Lazily evaluate primes until the highest-scoring remaining entry is guaranteed optimal.
# With k linear forms plus at most 1 Korselt exclusion (residue 0), a non-special prime p
# loses at most k_eff residues (s >= p - k_eff).
sub next_prime_entry ($state) {
    my $forms   = $state->{forms};
    my $k_eff   = $state->{k_eff};
    my $primes  = $state->{primes};
    my $ready   = $state->{ready};
    my $special = $state->{special_primes};
    my $f1_list = $state->{forbidden_one};

    while (1) {
        if ($state->{prime_idx} >= @$primes) {
            my $last_p = $primes->[-1] // 1;
            my $more   = primes($last_p + 1, $last_p * 2 + 1000);
            push @$primes, @$more if @$more;
        }

        if ($state->{prime_idx} < @$primes) {
            my $np = $primes->[$state->{prime_idx}];
            if (exists $special->{$np}) {
                $state->{prime_idx}++;
                next;
            }

            my $max_score = $np <= $k_eff + 1 ? 2e9 : log($np / ($np - $k_eff)) / log($np - $k_eff);

            if (!@$ready || $max_score > $ready->[0]{score}) {
                $state->{prime_idx}++;
                my $entry = prime_residues($forms, $np, $f1_list) or next;

                # Insert into @$ready maintaining descending score order.
                my ($lo, $hi) = (0, scalar(@$ready));
                while ($lo < $hi) {
                    my $mid = ($lo + $hi) >> 1;
                    $ready->[$mid]{score} >= $entry->{score} ? ($lo = $mid + 1) : ($hi = $mid);
                }
                splice(@$ready, $lo, 0, $entry);
                next;
            }
        }

        return shift(@$ready);
    }
}

# Create initial Carmichael sieve state for a canonicalized list of coprime linear forms.
sub new_sieve ($forms) {
    my $analysis = analyze_carmichael_constraints($forms);

    if ($analysis->{impossible}) {
        return {
                forms           => $forms,
                primes          => [],
                prime_idx       => 0,
                ready           => [],
                table_pool      => [],
                wheel_primes    => [],
                mod             => '1',
                mode            => 'native',
                residues_buf    => '',
                residue_cnt     => 0,
                tables          => {},
                special_primes  => {},
                forced_divisors => {},
                forbidden_one   => [],
                exc_primes      => $analysis->{exc_primes},
                k_eff           => scalar(@$forms),
               };
    }

    my $bound  = nth_prime_upper(scalar(@$forms) * 8 + 256);
    my $primes = primes(2, $bound);
    my $k_eff  = scalar(@$forms) + (@{$analysis->{forbidden_one}} ? 1 : 0);

    return {
            forms           => $forms,
            primes          => $primes,
            prime_idx       => 0,
            ready           => $analysis->{initial_ready},
            table_pool      => [],
            wheel_primes    => [],
            mod             => '1',
            mode            => 'native',
            residues_buf    => pack(PACK_FMT, 0),
            residue_cnt     => 1,
            tables          => {},
            special_primes  => $analysis->{special_primes},
            forced_divisors => $analysis->{forced_divisors},
            forbidden_one   => $analysis->{forbidden_one},
            exc_primes      => $analysis->{exc_primes},
            k_eff           => $k_eff,
           };
}

# Memory (bytes) held by a cached sieve's wheel buffer and bit tables.
sub sieve_bytes ($state) {
    my $bytes = length($state->{residues_buf});
    $bytes += length($_->[1]) for values %{$state->{tables}};
    return $bytes;
}

# Extend the packed CRT wheel with the most selective prime / prime-power moduli.
sub grow_wheel ($state, $width, $bounds_native) {
    my $k          = scalar(@{$state->{forms}});
    my $work_scale = $k >= 8 ? 16 + $k : 15;
    my $tpool      = $state->{table_pool};
    my $native_cap = $bounds_native ? NATIVE_INT_MAX : NATIVE_WHEEL_MAX;

    while ($state->{residue_cnt} > 0) {
        my $from_tpool = 0;
        my $cand;
        if (@$tpool) {
            my $next_lazy = next_prime_entry($state);
            if (!defined($next_lazy) || $tpool->[0]{score} >= $next_lazy->{score}) {
                unshift(@{$state->{ready}}, $next_lazy) if defined($next_lazy);
                $cand       = $tpool->[0];
                $from_tpool = 1;
            }
            else {
                $cand = $next_lazy;
            }
        }
        else {
            $cand = next_prime_entry($state) // last;
        }

        my $defer = sub { unshift(@{$state->{ready}}, $cand) unless $from_tpool };
        my ($p, $admissible) = @{$cand}{qw(p residues)};    # $p is modulus (prime or prime power)
        my ($mod, $len, $s) = ($state->{mod}, $state->{residue_cnt}, scalar(@$admissible));
        my $new_len = $len * $s;
        my $new_mod = mulint($mod, $p);

        if ($s == 0) {
            shift(@$tpool) if $from_tpool;
            push @{$state->{wheel_primes}}, $cand;
            @$state{qw(residues_buf residue_cnt mod tables)} = ('', 0, $new_mod, {});
            last;
        }

        my $target_mode;
        if (cmpint($new_mod, $native_cap) <= 0) {
            if ($new_len > MAX_WHEEL_NATIVE) { $defer->(); last; }
            $target_mode = 'native';
        }
        elsif (HAS_64BIT && !$bounds_native && cmpint($new_mod, PAIR_WHEEL_MAX) < 0) {
            if ($new_len > MAX_WHEEL_PAIR) { $defer->(); last; }
            $target_mode = 'pair';
        }
        else {
            $defer->();
            last;
        }

        if (cmpint(mulint($mod, mulint($p, $s)), mulint($width, mulint($work_scale, $p - $s))) >= 0) {
            $defer->();
            last;
        }

        shift(@$tpool) if $from_tpool;
        push @{$state->{wheel_primes}}, $cand;

        # CRT Sorted Bucketing (valid for any pairwise coprime moduli $mod and $p).
        my $mod_inv = invmod(modint($mod, $p), $p);
        my @sigma   = map { mulmod($_, $mod_inv, $p) } @$admissible;
        my @steps   = map {
            my $rho = $_;
            [sort { $a <=> $b } map { ($_ - $rho) % $p } @sigma]
        } 0 .. $p - 1;

        my @buckets = ('') x $p;
        my $buf     = $state->{residues_buf};

        if ($state->{mode} eq 'native' && $target_mode eq 'native') {
            my $mod_iv  = 0 + "$mod";
            my @mod_t   = map { $mod_iv * $_ } 0 .. $p - 1;
            my $bytes   = length($buf);
            my $small_p = HAS_64BIT || $p <= 46340;

            for (my $off = 0 ; $off < $bytes ; $off += NATIVE_CHUNK_BYTES) {
                for my $r (unpack(PACK_FMT . '*', substr($buf, $off, NATIVE_CHUNK_BYTES))) {
                    my $rho = $small_p ? ((($r % $p) * $mod_inv) % $p) : mulmod($r % $p, $mod_inv, $p);
                    $buckets[$_] .= pack(PACK_FMT, $r + $mod_t[$_]) for @{$steps[$rho]};
                }
            }
        }
        else {
            # Two-limb radix-2^48 CRT expansion (64-bit only: native -> pair or pair -> pair).
            my ($mh,      $ml)     = divrem($mod, RADIX_STR);
            my ($mod_hi,  $mod_lo) = (0 + "$mh", 0 + "$ml");
            my (@step_hi, @step_lo);
            my ($acc_hi,  $acc_lo) = (0, 0);

            for my $t (0 .. $p - 1) {
                ($step_hi[$t], $step_lo[$t]) = ($acc_hi, $acc_lo);
                $acc_lo += $mod_lo;
                $acc_hi += $mod_hi + ($acc_lo >> RADIX_BITS);
                $acc_lo &= RADIX_MASK;
            }

            my $bytes = length($buf);
            if ($state->{mode} eq 'native') {
                for (my $off = 0 ; $off < $bytes ; $off += NATIVE_CHUNK_BYTES) {
                    for my $r (unpack('Q*', substr($buf, $off, NATIVE_CHUNK_BYTES))) {
                        my ($r_hi, $r_lo) = ($r >> RADIX_BITS, $r & RADIX_MASK);
                        my $rho = (($r % $p) * $mod_inv) % $p;
                        for my $t (@{$steps[$rho]}) {
                            my $nlo = $r_lo + $step_lo[$t];
                            my $nhi = $r_hi + $step_hi[$t] + ($nlo >> RADIX_BITS);
                            $buckets[$t] .= pack('QQ', $nhi, $nlo & RADIX_MASK);
                        }
                    }
                }
            }
            else {
                my $r48_mod_p = modint(RADIX_STR, $p);
                for (my $off = 0 ; $off < $bytes ; $off += PAIR_CHUNK_BYTES) {
                    my @vals = unpack('Q*', substr($buf, $off, PAIR_CHUNK_BYTES));
                    for (my $i = 0 ; $i < @vals ; $i += 2) {
                        my ($r_hi, $r_lo) = ($vals[$i], $vals[$i + 1]);
                        my $rho = (((($r_hi % $p) * $r48_mod_p + ($r_lo % $p)) % $p) * $mod_inv) % $p;
                        for my $t (@{$steps[$rho]}) {
                            my $nlo = $r_lo + $step_lo[$t];
                            my $nhi = $r_hi + $step_hi[$t] + ($nlo >> RADIX_BITS);
                            $buckets[$t] .= pack('QQ', $nhi, $nlo & RADIX_MASK);
                        }
                    }
                }
            }
        }

        $buf = '';
        @$state{qw(residues_buf residue_cnt mod mode tables)} = (join('', @buckets), $new_len, $new_mod, $target_mode, {});
    }
}

# Build a bit-sieve table of period Q = prod(moduli): bit i is 1 iff (i mod M) is admissible for all entries.
sub make_table ($group) {
    my $period = vecprod(map { $_->{p} } @$group);
    my $combined;
    for my $entry (@$group) {
        my ($p, $admissible) = @{$entry}{qw(p residues)};
        my $pattern = "\0" x $p;
        substr($pattern, $_, 1, "\1") for @$admissible;
        my $tiled = $pattern x divint($period, $p);
        $combined = defined($combined) ? ($combined &. $tiled) : $tiled;
    }
    return [$period, pack('b*', $combined)];
}

# Group post-wheel moduli into compact bit tables while period Q <= 5 * expected_candidates.
sub build_tables ($state, $width) {
    my ($mod, $len) = @{$state}{qw(mod residue_cnt)};
    my @used = @{$state->{wheel_primes}};
    return ([], [], \@used) if $len == 0;

    my $candidates = (0 + "$width") * $len / (0 + "$mod");
    my $tpool      = $state->{table_pool};
    my $idx        = 0;
    my (@periods, @tables);

    while (@tables < MAX_TABLES) {
        my $max_period = $candidates * 5;
        $max_period = MAX_TABLE_PERIOD if $max_period > MAX_TABLE_PERIOD;

        my ($group_period, $pass_rate, @group) = (1, 1);
        while (1) {
            if ($idx >= @$tpool) {
                my $next = next_prime_entry($state) // last;
                push @$tpool, $next;
            }
            my $cand = $tpool->[$idx];
            last if $group_period * $cand->{p} > $max_period;
            $idx++;
            push @group, $cand;
            $group_period *= $cand->{p};
            $pass_rate    *= @{$cand->{residues}} / $cand->{p};
        }

        last if !@group || $pass_rate > 0.9;

        my $key   = join(',', map { $_->{p} } @group);
        my $table = ($state->{tables}{$key} //= make_table(\@group));
        push @periods, $table->[0];
        push @tables,  $table->[1];
        push @used,    @group;
        $candidates *= $pass_rate;
    }

    return (\@periods, \@tables, \@used);
}

# True iff a*m + b is prime for every [a, b] in $forms.
sub is_solution ($m, $forms) {
    my @vals;
    for my $form (@$forms) {
        my $v = muladdint($form->[0], $m, $form->[1]);
        return 0 if !is_prob_prime($v);
        push @vals, $v;
    }
    for my $v (@vals) {
        return 0 if !is_prime($v);
    }
    return 1;
}

# Direct odd scan without wheel construction for tiny intervals (W <= 24).
sub tiny_range ($A, $B, $active, $bounds_native, $max_abs_m, $limit) {
    my @sorted = sort { cmpint(absint($b->[0]), absint($a->[0])) || cmpint(absint($b->[1]), absint($a->[1])) } @$active;

    my (@native, @big);
    for my $form (@sorted) {
        my ($a, $b) = @$form;
        if (   $bounds_native
            && cmpint(absint($a), NATIVE_INT_MAX) <= 0
            && cmpint(absint($b), NATIVE_INT_MAX) <= 0
            && ($max_abs_m == 0 || cmpint(absint($a), divint(subint(NATIVE_INT_MAX, absint($b)), $max_abs_m)) <= 0)) {
            push @native, [0 + "$a", 0 + "$b"];
        }
        else {
            push @big, $form;
        }
    }

    my @sol;
    if ($bounds_native && !@big) {
        my ($a_iv, $b_iv) = (0 + "$A", 0 + "$B");
        $a_iv++ if !($a_iv & 1);
      CAND: for (my $m = $a_iv ; $m <= $b_iv ; $m += 2) {
            for my $form (@native) {
                is_prime($form->[0] * $m + $form->[1]) or next CAND;
            }
            is_carmichael_exact($m) or next CAND;
            push @sol, $m;
            last if defined($limit) && @sol >= $limit;
        }
    }
    else {
        my $m = modint($A, 2) == 0 ? addint($A, 1) : $A;
      CAND_BIG: for ( ; cmpint($m, $B) <= 0 ; $m = addint($m, 2)) {
            if (@native) {
                my $m_iv = 0 + "$m";
                for my $form (@native) {
                    is_prime($form->[0] * $m_iv + $form->[1]) or next CAND_BIG;
                }
            }
            is_solution($m, \@big) && is_carmichael_exact($m) or next CAND_BIG;
            push @sol, $m;
            last if defined($limit) && @sol >= $limit;
        }
    }

    return \@sol;
}

# Compile and cache an in-place chunked period scanner with bit-table lookups, inline
# joint Korselt checks, optional excluded-prime GCD check, base-2 Fermat pre-screening,
# linear-form primality tests, and exact Carmichael verification.
sub get_scanner ($mode, $is_native_scan, $has_zE, $periods, $kmods, $native_forms, $big_forms) {
    state %scan_cache;
    my $scan_key = join(
                        '|',
                        $mode,
                        $is_native_scan ? 1 : 0,
                        $has_zE         ? 1 : 0,
                        scalar(@$big_forms),
                        join(',', @$periods),
                        join(',', @$kmods),
                        join(';', map { "$_->[0],$_->[1]" } @$native_forms),
                       );
    return $scan_cache{$scan_key} if exists $scan_cache{$scan_key};

    my $native_checks = join("\n                ", map { "is_prime($_->[0] * \$m + ($_->[1])) or next;" } @$native_forms);
    my $r_always_ui   = !HAS_64BIT || HAS_64BIT_GMP;

    my $set_zr = '';
    if ($mode eq 'native') {
        if ($r_always_ui) {
            $set_zr = '                Math::GMPz::Rmpz_set_ui($z_r, $r);' . "\n";
        }
        else {
            $set_zr = <<'ZR_NAT_SPLIT';
                if ($r <= 0xFFFFFFFF) {
                    Math::GMPz::Rmpz_set_ui($z_r, $r);
                }
                else {
                    Math::GMPz::Rmpz_set_ui($z_r, $r >> 32);
                    Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 32);
                    Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r & 0xFFFFFFFF);
                }
ZR_NAT_SPLIT
        }
    }
    else {
        # Pair mode (64-bit Perl only): r = r_hi * 2^48 + r_lo with r_hi < 2^60, r_lo < 2^48.
        if (HAS_64BIT_GMP) {
            $set_zr = <<'ZR_PAIR_64';
                    Math::GMPz::Rmpz_set_ui($z_r, $r_hi);
                    Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 48);
                    Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_lo);
ZR_PAIR_64
        }
        else {
            $set_zr = <<'ZR_PAIR_32';
                    Math::GMPz::Rmpz_set_ui($z_r, $r_hi >> 32);
                    Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 32);
                    Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_hi & 0xFFFFFFFF);
                    Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 32);
                    Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_lo >> 16);
                    Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 16);
                    Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_lo & 0xFFFF);
ZR_PAIR_32
        }
    }

    my ($pre_code, $exact_code) = ('', '');
    if (@$big_forms) {
        my (@pre_lines, @exact_lines);
        for my $j (0 .. $#$big_forms) {
            my $addmul =
              ($mode eq 'native')
              ? (
                 $r_always_ui
                 ? "Math::GMPz::Rmpz_addmul_ui(\$z_t, \$z_a[$j], \$r)"
                 : "(\$r <= 0xFFFFFFFF ? Math::GMPz::Rmpz_addmul_ui(\$z_t, \$z_a[$j], \$r) : Math::GMPz::Rmpz_addmul(\$z_t, \$z_a[$j], \$z_r))"
                )
              : "Math::GMPz::Rmpz_addmul(\$z_t, \$z_a[$j], \$z_r)";

            push @pre_lines,
              "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); $addmul; "
              . "Math::GMPz::Rmpz_sgn(\$z_t) > 0 && Math::GMPz::Rmpz_probab_prime_p(\$z_t, 1) > 0 or next;";
            push @exact_lines,
              "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); $addmul; "
              . "is_prime(Math::GMPz::Rmpz_get_str(\$z_t, 10)) or next;";
        }
        $pre_code   = join("\n                ", @pre_lines);
        $exact_code = join("\n                ", @exact_lines);
    }

    my $gcd_block = $has_zE
      ? "Math::GMPz::Rmpz_gcd(\$z_t, \$z_m, \$z_E); Math::GMPz::Rmpz_cmp_ui(\$z_t, 1) == 0 or next;"
      : '';

    my $fermat_block = <<'FERMAT_2';
                Math::GMPz::Rmpz_sub_ui($z_mm1, $z_m, 1);
                Math::GMPz::Rmpz_powm($z_t, $z_a2, $z_mm1, $z_m);
                Math::GMPz::Rmpz_cmp_ui($z_t, 1) == 0 or next;
FERMAT_2

    my @klines;
    for (my $i = 0 ; $i < @$kmods ; $i += 3) {
        my ($p, $pm1, $p2) = @$kmods[$i, $i + 1, $i + 2];
        my ($i1, $i2)      = ($i + 1, $i + 2);
        if ($is_native_scan) {
            push @klines, "(\$m % $p == 0 && (\$m % $pm1 != 1 || \$m % $p2 == 0)) and next;";
        }
        elsif ($mode eq 'native') {
            push @klines,
              "if ((\$kq[$i] + (\$r % $p)) % $p == 0) { ((\$kq[$i1] + (\$r % $pm1)) % $pm1 == 1 && (\$kq[$i2] + (\$r % $p2)) % $p2 != 0) or next; }";
        }
        else {
            push @klines,
              "if ((\$kq[$i] + (\$r_hi % $p) * \$kr48[$i] + (\$r_lo % $p)) % $p == 0) { ((\$kq[$i1] + (\$r_hi % $pm1) * \$kr48[$i1] + (\$r_lo % $pm1)) % $pm1 == 1 && (\$kq[$i2] + (\$r_hi % $p2) * \$kr48[$i2] + (\$r_lo % $p2)) % $p2 != 0) or next; }";
        }
    }
    my $korselt_checks = join("\n                ", @klines);

    my $code;
    if ($mode eq 'native') {
        my $lookups = join("\n                ", map { "vec(\$tab[$_], (\$q[$_] + \$r) % $periods->[$_], 1) or next;" } 0 .. $#$periods);
        my $body;

        if ($is_native_scan) {
            my $big_block = '';
            if (@$big_forms) {
                if ($r_always_ui) {
                    $big_block = <<"BIG_DIRECT_UI";
                $pre_code
                $exact_code
BIG_DIRECT_UI
                }
                else {
                    $big_block = <<"BIG_COND_ZR";
                if (\$r > 0xFFFFFFFF) {
                    Math::GMPz::Rmpz_set_ui(\$z_r, \$r >> 32);
                    Math::GMPz::Rmpz_mul_2exp(\$z_r, \$z_r, 32);
                    Math::GMPz::Rmpz_add_ui(\$z_r, \$z_r, \$r & 0xFFFFFFFF);
                }
                $pre_code
                $exact_code
BIG_COND_ZR
                }
            }

            $body = <<"BODY_NAT_M";
                my \$m = \$base + \$r;
                $korselt_checks
                is_pseudoprime(\$m, 2) or next;
                is_prime(\$m) and next;
                is_carmichael(\$m) or next;
                $native_checks
                $big_block
                is_carmichael_exact(\$m) or next;
BODY_NAT_M
        }
        else {
            $body = <<"BODY_BIG_M";
                $korselt_checks
$set_zr
                Math::GMPz::Rmpz_add(\$z_m, \$z_base, \$z_r);
                $gcd_block
                $pre_code
$fermat_block
                $exact_code
                my \$m = Math::GMPz::Rmpz_get_str(\$z_m, 10);
                is_carmichael_exact(\$m) or next;
BODY_BIG_M
        }

        $code = <<"SCAN_NATIVE";
        sub (\$buf_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$kq_ref, \$kr48_ref, \$z_base, \$z_m, \$z_mm1, \$z_a2, \$z_r, \$z_t, \$z_E, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
            my \@kq   = \@\$kq_ref;
            my \@z_a  = \@\$za_ref;
            my \@z_ab = \@\$zab_ref;

            my \$off = \$lo << @{[PACK_SHIFT]};
            my \$end = \$hi << @{[PACK_SHIFT]};
            while (\$off < \$end) {
                my \$take = \$end - \$off;
                \$take = @{[NATIVE_CHUNK_BYTES]} if \$take > @{[NATIVE_CHUNK_BYTES]};
                for my \$r (unpack('@{[PACK_FMT]}*', substr(\$\$buf_ref, \$off, \$take))) {
                    $lookups
$body                    \$on_match->(\$m) and return 1;
                }
                \$off += \$take;
            }
            return 0;
        }
SCAN_NATIVE
    }
    else {
        my $lookups = join(
            "\n                    ",
            map { "vec(\$tab[$_], (\$q[$_] + (\$r_hi % $periods->[$_]) * \$r48[\$_] + (\$r_lo % $periods->[$_])) % $periods->[$_], 1) or next;" }
              0 .. $#$periods
        );

        $code = <<"SCAN_PAIR";
        sub (\$buf_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$kq_ref, \$kr48_ref, \$z_base, \$z_m, \$z_mm1, \$z_a2, \$z_r, \$z_t, \$z_E, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
            my \@r48  = \@\$r48_ref;
            my \@kq   = \@\$kq_ref;
            my \@kr48 = \@\$kr48_ref;
            my \@z_a  = \@\$za_ref;
            my \@z_ab = \@\$zab_ref;

            my \$off = \$lo << 4;
            my \$end = \$hi << 4;
            while (\$off < \$end) {
                my \$take = \$end - \$off;
                \$take = @{[PAIR_CHUNK_BYTES]} if \$take > @{[PAIR_CHUNK_BYTES]};
                my \@vals = unpack('Q*', substr(\$\$buf_ref, \$off, \$take));
                for (my \$i = 0 ; \$i < \@vals ; \$i += 2) {
                    my (\$r_hi, \$r_lo) = (\$vals[\$i], \$vals[\$i + 1]);
                    $lookups
                    $korselt_checks
$set_zr
                    Math::GMPz::Rmpz_add(\$z_m, \$z_base, \$z_r);
                    $gcd_block
                    $pre_code
$fermat_block
                    $exact_code
                    my \$m = Math::GMPz::Rmpz_get_str(\$z_m, 10);
                    is_carmichael_exact(\$m) or next;
                    \$on_match->(\$m) and return 1;
                }
                \$off += \$take;
            }
            return 0;
        }
SCAN_PAIR
    }

    my $fn = eval $code // die $@;
    %scan_cache = () if keys(%scan_cache) >= 128;
    return ($scan_cache{$scan_key} = $fn);
}

# Sorted arrayref of Carmichael numbers m in [A, B] such that a*m + b is prime for every [a, b] in $forms.
# When $limit is defined, stops once the smallest $limit solutions are found.
sub carmichael_linear_form_primes_in_range ($A, $B, $forms, $limit = undef) {
    ($A, $B) = (addint($A, 0), addint($B, 0));
    $A = MIN_CARMICHAEL if cmpint($A, MIN_CARMICHAEL) < 0;

    if (defined($limit)) {
        $limit = addint($limit, 0);
        return [] if cmpint($limit, 0) <= 0;
        $limit = 0 + "$limit" if cmpint($limit, ~0) <= 0;
    }

    return [] if cmpint($A, $B) > 0 || !@$forms;

    my @forms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$forms;
    my @active;

    # 1. Reduce degenerate forms (a == 0, gcd(a, b) > 1, or +/-(m)).
    for my $form (@forms) {
        my ($a, $b) = @$form;
        if (cmpint($a, 0) == 0) {
            return [] if !is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if (cmpint($g, 1) > 0) {
            my ($m0, $rem) = divrem(subint($g, $b), $a);
            return [] if cmpint($rem, 0) != 0;
            return (cmpint($A, $m0) <= 0 && cmpint($m0, $B) <= 0 && is_solution($m0, \@forms) && is_carmichael_exact($m0)) ? [$m0] : [];
        }
        # Every Carmichael number is composite, so +/- m cannot be prime.
        return [] if cmpint(absint($a), 1) == 0 && cmpint($b, 0) == 0;
        push @active, $form;
    }

    if (!@active) {
        my @all;
        my $m = modint($A, 2) == 0 ? addint($A, 1) : $A;
        while (cmpint($m, $B) <= 0) {
            if (is_carmichael_exact($m)) {
                push @all, $m;
                last if defined($limit) && @all >= $limit;
            }
            $m = addint($m, 2);
        }
        return \@all;
    }

    my $width         = addint(subint($B, $A), 1);
    my $bounds_native = (cmpint(absint($A), NATIVE_INT_MAX) <= 0 && cmpint(absint($B), NATIVE_INT_MAX) <= 0);
    my $max_abs_m     = $bounds_native ? (cmpint(absint($A), absint($B)) > 0 ? absint($A) : absint($B)) : 0;

    # 2. Bypass wheel construction for tiny ranges.
    return tiny_range($A, $B, \@active, $bounds_native, $max_abs_m, $limit) if cmpint($width, TINY_RANGE_WIDTH) <= 0;

    # 3. Canonicalize form ordering so equivalent form-sets share cached wheels and tables.
    @active =
      sort { cmpint(absint($a->[0]), absint($b->[0])) || cmpint(absint($a->[1]), absint($b->[1])) || cmpint($a->[0], $b->[0]) || cmpint($a->[1], $b->[1]) }
      @active;

    state %sieve_cache;
    state @sieve_lru;
    my $cache_key = join(';', map { "$_->[0],$_->[1]" } @active);
    my $state     = $sieve_cache{$cache_key};
    if (!defined($state) || ($bounds_native && $state->{mode} ne 'native')) {
        $state = $sieve_cache{$cache_key} = new_sieve(\@active);
    }
    @sieve_lru = ((grep { $_ ne $cache_key } @sieve_lru), $cache_key);

    grow_wheel($state, $width, $bounds_native);
    my ($mod, $mode, $buf, $len) = @{$state}{qw(mod mode residues_buf residue_cnt)};
    my ($periods, $tables, $used) = build_tables($state, $width);

    # Keep LRU sieve cache within state and memory limits (never evicting the current state).
    {
        my $total_bytes = 0;
        $total_bytes += sieve_bytes($sieve_cache{$_}) for @sieve_lru;
        while (@sieve_lru > 1 && ($total_bytes > MAX_CACHE_BYTES || @sieve_lru > MAX_CACHE_STATES)) {
            $total_bytes -= sieve_bytes(delete $sieve_cache{shift(@sieve_lru)});
        }
    }

    # 4. Partition forms into native-fitting vs. multi-precision, ordered largest-first.
    my $is_native_scan = ($mode eq 'native') && $bounds_native;
    my (@native_forms, @big_forms);
    for my $form (reverse @active) {
        my ($a, $b) = @$form;
        if (   $is_native_scan
            && cmpint(absint($a), NATIVE_INT_MAX) <= 0
            && cmpint(absint($b), NATIVE_INT_MAX) <= 0
            && ($max_abs_m == 0 || cmpint(absint($a), divint(subint(NATIVE_INT_MAX, absint($b)), $max_abs_m)) <= 0)) {
            push @native_forms, $form;
        }
        else {
            push @big_forms, $form;
        }
    }

    # 5. Exact exception set: covers every prime used in the wheel, bit tables, forced-divisor
    #    deductions, and forbidden_one deductions (since a_i*m + b_i = p is still prime).
    my (%used_primes, %zero_forbidden_in_used);
    for my $entry (@$used) {
        my $p = $entry->{prime} // $entry->{p};
        $used_primes{$p} = 1;
        if ($p == $entry->{p} && !(grep { $_ == 0 } @{$entry->{residues}})) {
            $zero_forbidden_in_used{$p} = 1;
        }
    }

    my %exc_prime_set     = (%{$state->{exc_primes}}, %used_primes);
    my @exc_primes_sorted = sort { $a <=> $b } keys %exc_prime_set;
    my %exceptions;

    if (@exc_primes_sorted) {
        my ($p_min, $p_max) = ($exc_primes_sorted[0], $exc_primes_sorted[-1]);

        for my $form (@active) {
            my ($a, $b) = @$form;
            my $val_A = addint(mulint($a, $A), $b);
            my $val_B = addint(mulint($a, $B), $b);
            my ($lo_p, $hi_p) = cmpint($val_A, $val_B) <= 0 ? ($val_A, $val_B) : ($val_B, $val_A);

            next if cmpint($lo_p, $p_max) > 0 || cmpint($hi_p, $p_min) < 0;

            my $eff_min = cmpint($lo_p, $p_min) > 0 ? 0 + "$lo_p" : $p_min;
            my $eff_max = cmpint($hi_p, $p_max) < 0 ? 0 + "$hi_p" : $p_max;

            for my $p (@exc_primes_sorted) {
                next if $p < $eff_min;
                last if $p > $eff_max;
                my ($m, $rem) = divrem(subint($p, $b), $a);
                next if cmpint($rem, 0) != 0;
                $exceptions{$m} = $m if cmpint($m, $A) >= 0 && cmpint($m, $B) <= 0;
            }
        }
    }

    my @exc_sol = sort { cmpint($a, $b) } grep { is_solution($_, \@active) && is_carmichael_exact($_) } values %exceptions;
    my $exc_idx = 0;
    my @sol;

    # 6. Scan wheel periods across [A, B], merging exceptions in sorted order.
    if ($len > 0) {
        my $f1_list         = $state->{forbidden_one};
        my $forced_divisors = $state->{forced_divisors};

        # Select small eligible non-forced primes for inline joint Korselt checks.
        my @kmods;
        my $kcnt = 0;
        for my $p (@{primes(3, MAX_KORSELT_PRIME)}) {
            last if $kcnt >= MAX_KORSELT_CHECK_PRIMES;
            next if exists $forced_divisors->{$p} || exists $zero_forbidden_in_used{$p};
            my $excl = 0;
            for my $q (@$f1_list) {
                last if $q >= $p;
                if (($p - 1) % $q == 0) {
                    $excl = 1;
                    last;
                }
            }
            next if $excl;
            push @kmods, ($p, $p - 1, $p * $p);
            $kcnt++;
        }

        # Product of excluded primes beyond the wheel/tables for big/pair mode GCD filtering.
        my $E;
        my $has_zE = 0;
        if (!$is_native_scan && @$f1_list) {
            my @exc_gcd;
            for my $p (@{primes(3, MAX_EXCLUDED_GCD_PRIME)}) {
                next if exists $used_primes{$p} || exists $forced_divisors->{$p};
                for my $q (@$f1_list) {
                    last if $q >= $p;
                    if (($p - 1) % $q == 0) {
                        push @exc_gcd, $p;
                        last;
                    }
                }
            }
            if (@exc_gcd) {
                $E      = vecprod(@exc_gcd);
                $has_zE = 1;
            }
        }

        my @r48_mod_Q = $mode eq 'pair' ? (map { modint(RADIX_STR, $_) } @$periods) : ();
        my @kr48      = $mode eq 'pair' ? (map { modint(RADIX_STR, $_) } @kmods)   : ();
        my $scan      = get_scanner($mode, $is_native_scan, $has_zE, $periods, \@kmods, \@native_forms, \@big_forms);
        my $buf_ref   = \$buf;

        my ($z_base, $z_m, $z_mm1, $z_a2, $z_r, $z_t, $z_E, @z_a, @z_ab);
        if (@big_forms) {
            $z_base = Math::GMPz::Rmpz_init_nobless();
            $z_m    = Math::GMPz::Rmpz_init_nobless();
            $z_mm1  = Math::GMPz::Rmpz_init_nobless();
            $z_a2   = Math::GMPz::Rmpz_init_nobless();
            $z_r    = Math::GMPz::Rmpz_init_nobless();
            $z_t    = Math::GMPz::Rmpz_init_nobless();
            Math::GMPz::Rmpz_set_ui($z_a2, 2);
            if ($has_zE) {
                $z_E = Math::GMPz::Rmpz_init_nobless();
                Math::GMPz::Rmpz_set_str($z_E, "$E", 10);
            }
            for my $j (0 .. $#big_forms) {
                $z_a[$j]  = Math::GMPz::Rmpz_init_nobless();
                $z_ab[$j] = Math::GMPz::Rmpz_init_nobless();
                Math::GMPz::Rmpz_set_str($z_a[$j], "$big_forms[$j][0]", 10);
            }
        }

        my $on_match = sub ($m) {
            while ($exc_idx < @exc_sol && cmpint($exc_sol[$exc_idx], $m) < 0) {
                push @sol, $exc_sol[$exc_idx++];
                return 1 if defined($limit) && @sol >= $limit;
            }
            push @sol, $m;
            return (defined($limit) && @sol >= $limit) ? 1 : 0;
        };

        my $rem  = modint($A, $mod);
        my $base = subint($A, $rem);

        my @q      = map { modint($base, $_) } @$periods;
        my @step_q = map { modint($mod,  $_) } @$periods;
        my $nQ     = scalar(@$periods);

        my @kq     = map { modint($base, $_) } @kmods;
        my @kstep  = map { modint($mod,  $_) } @kmods;
        my $nK     = scalar(@kmods);

        while (cmpint($base, $B) <= 0) {
            while ($exc_idx < @exc_sol && cmpint($exc_sol[$exc_idx], $base) <= 0) {
                push @sol, $exc_sol[$exc_idx++];
                last if defined($limit) && @sol >= $limit;
            }
            last if defined($limit) && @sol >= $limit;

            my $lo = cmpint($base,             $A) < 0   ? lower_bound($buf_ref, $len, $mode, subint($A, $base),            $mod) : 0;
            my $hi = cmpint(subint($B, $base), $mod) < 0 ? lower_bound($buf_ref, $len, $mode, addint(subint($B, $base), 1), $mod) : $len;

            if ($lo < $hi) {
                if (@big_forms) {
                    Math::GMPz::Rmpz_set_str($z_base, "$base", 10);
                    for my $j (0 .. $#big_forms) {
                        Math::GMPz::Rmpz_set_str($z_t, "$big_forms[$j][1]", 10);
                        Math::GMPz::Rmpz_mul($z_ab[$j], $z_a[$j], $z_base);
                        Math::GMPz::Rmpz_add($z_ab[$j], $z_ab[$j], $z_t);
                    }
                }

                my $base_arg = $is_native_scan ? (0 + "$base") : $base;
                $scan->($buf_ref, $lo, $hi, $base_arg, $tables, \@q, \@r48_mod_Q, \@kq, \@kr48, $z_base, $z_m, $z_mm1, $z_a2, $z_r, $z_t, $z_E, \@z_a, \@z_ab, $on_match)
                  and last;
            }

            $base = addint($base, $mod);
            for (my $j = 0 ; $j < $nQ ; $j++) {
                $q[$j] += $step_q[$j];
                $q[$j] -= $periods->[$j] if $q[$j] >= $periods->[$j];
            }
            for (my $j = 0 ; $j < $nK ; $j++) {
                $kq[$j] += $kstep[$j];
                $kq[$j] -= $kmods[$j] if $kq[$j] >= $kmods[$j];
            }
        }
    }

    while ($exc_idx < @exc_sol && (!defined($limit) || @sol < $limit)) {
        push @sol, $exc_sol[$exc_idx++];
    }

    return \@sol;
}

# Least Carmichael number m >= 561 such that all linear forms are prime.
# Practical for smaller constellations; use range-sieving or constructive generators above ~10^15.
sub find_first ($forms) {
    my ($A, $B) = (MIN_CARMICHAEL, 1 << 12);
    while (1) {
        my $sol = carmichael_linear_form_primes_in_range($A, $B, $forms, 1);
        return $sol->[0] if @$sol;
        ($A, $B) = (addint($B, 1), mulint(2, $B));
    }
}

# Reference brute-force implementation for tests.
sub brute ($A, $B, $forms) {
    my @forms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$forms;
    my $m     = cmpint($A, MIN_CARMICHAEL) < 0 ? MIN_CARMICHAEL : addint($A, 0);
    $m = addint($m, 1) if modint($m, 2) == 0;
    my ($end, @sol) = (addint($B, 0));
    while (cmpint($m, $end) <= 0) {
        push @sol, $m if is_solution($m, \@forms) && is_carmichael_exact($m);
        $m = addint($m, 2);
    }
    return \@sol;
}

# Allow library use via `require` or direct CLI query `script.pl A B a1,b1 [a2,b2 ...]`.
return 1 if caller;
if (@ARGV) {
    die "Usage: $0 A B a1,b1 [a2,b2 ...]\n" if @ARGV < 3;
    my ($A, $B, @specs) = @ARGV;
    my @forms = map { /\A([+-]?\d+),([+-]?\d+)\z/ ? [$1, $2] : die "Invalid form '$_'\n" } @specs;
    say $_ for @{carmichael_linear_form_primes_in_range($A, $B, \@forms)};
    exit 0;
}

# ---------------------------------------------------------------------------
# Test Suite
# ---------------------------------------------------------------------------

# Basic Carmichael + linear-form queries
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, 2]]),          [561, 2465], 'Carmichael m with m+2 prime <= 3000');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, -4], [1, 2]]), [561],       'Carmichael m with m-4 and m+2 prime <= 3000');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, -2], [1, 4]]), [1105],      'Carmichael m with m-2 and m+4 prime <= 3000');

# Edge cases, constant forms, limit, and impossible constraints
is_deeply(carmichael_linear_form_primes_in_range(1000, 500, [[1, 2]]), [], 'Empty when A > B');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, []),         [], 'Empty when form list is empty');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, 2]], 0), [], 'Empty when limit == 0');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, 2]], 1), [561], 'Limit == 1');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, 0]]),    [], 'Impossible: m cannot be prime');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, 1]]),    [], 'Impossible: m+1 is even');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[1, -1]]),   [], 'Impossible: m-1 is even');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[0, 2]]),    [561, 1105, 1729, 2465, 2821], 'Constant prime form returns all Carmichaels');
is_deeply(carmichael_linear_form_primes_in_range(1, 3000, [[0, 4]]),    [], 'Constant composite form returns empty');
is_deeply(carmichael_linear_form_primes_in_range(561, 561, [[1, 2]]),   [561], 'Exact single-point hit (tiny range)');
is_deeply(carmichael_linear_form_primes_in_range(562, 562, [[1, 2]]),   [],    'Even single-point miss (tiny range)');
is_deeply(carmichael_linear_form_primes_in_range(561, 570, [[1, 2]]),   [561], 'Tiny range containing 561');

# Korselt contradiction collapse: forcing both 3 | m and 7 | m contradicts 3 | (7-1) | (m-1)
is_deeply(
          carmichael_linear_form_primes_in_range(1, 1_000_000, [[1, -6], [1, -4], [1, -2], [1, 2], [1, 4], [1, 6]]),
          [],
          'Immediate collapse on Korselt forced-divisor contradiction (3 | m and 7 | m)'
         );

# Exact exception handling when forbidden_one removes valid prime divisors of m
is_deeply(
          carmichael_linear_form_primes_in_range(1700, 1760, [[1, -1726], [1, -1724]]),
          [1729],
          'Exception recovery: 1729 = 7*13*19 with 3 in forbidden_one (forms yield 3, 5)'
         );
is_deeply(
          carmichael_linear_form_primes_in_range(561, 600, [[1, -559], [1, 2]]),
          [561],
          'Exception recovery: 561 with 2 in forbidden_one (forms yield 2, 563)'
         );

# Form permutation invariance and canonical sieve cache reuse
is_deeply(
          carmichael_linear_form_primes_in_range(1, 3000, [[1, 2], [1, -4]]),
          carmichael_linear_form_primes_in_range(1, 3000, [[1, -4], [1, 2]]),
          'Form order invariance'
         );

# Non-unit/negative coefficients and native m with multi-precision form
is_deeply(
          carmichael_linear_form_primes_in_range(561, 3000, [[2, 1], [-1, 1000]]),
          brute(561, 3000, [[2, 1], [-1, 1000]]),
          'Non-unit and negative leading coefficients match brute'
         );
is_deeply(
          carmichael_linear_form_primes_in_range(561, 3000, [[1, '100000000000000000000']]),
          brute(561, 3000, [[1, '100000000000000000000']]),
          'Native m with multi-precision linear form matches brute'
         );

# OEIS A308086: Carmichael c with c-4, c-2, c+2 prime (a(1) = 656601 = 3*11*101*197)
{
    my $a308086_forms = [[1, -4], [1, -2], [1, 2]];
    is_deeply(
              carmichael_linear_form_primes_in_range(656601 - 5000, 656601, $a308086_forms),
              [656601],
              'A308086 a(1) = 656601'
             );
    is_deeply(
              carmichael_linear_form_primes_in_range(656601 - 1000, 656601 + 1000, $a308086_forms),
              brute(656601 - 1000, 656601 + 1000, $a308086_forms),
              'A308086 window matches brute'
             );
}

# Target constellation: Carmichael c such that c-4, c-2, c+2, c+4 are all prime
my $target_forms = [[1, -4], [1, -2], [1, 2], [1, 4]];
my @known_terms  = (
    '2162047771099460687745',
    '5907293897507586869186248712967265665',
    '16030898110905504682398158954397323265',
    '194283294739242674882232293606657572545',
    '390585702088805803805883310564419251745',
    '438951379105828901832409284979904063745',
    '6128381514199960044103804583091256001985',
    '22641955615218380340306968199690143537985',
    '23964315547457326471147890094777878767745',
    '40717010217457082342313879433358234054145',
    '74304924978979692503805526321353400004865',
);

is_deeply(
          carmichael_linear_form_primes_in_range(subint($known_terms[0], 50_000), addint($known_terms[0], 50_000), $target_forms),
          [$known_terms[0]],
          'c-4, c-2, c+2, c+4 window around a(1) = 2162047771099460687745'
         );

is_deeply(
          carmichael_linear_form_primes_in_range(subint($known_terms[1], 1_000), addint($known_terms[1], 1_000), $target_forms),
          brute(subint($known_terms[1], 1_000), addint($known_terms[1], 1_000), $target_forms),
          '37-digit term window matches brute'
         );

done_testing();

say "\n=> Verifying provided Carmichael numbers c with c-4, c-2, c+2, c+4 all prime";
for my $c (@known_terms) {
    my $found = carmichael_linear_form_primes_in_range(subint($c, 10_000), addint($c, 10_000), $target_forms);
    say "$c -> [", join(', ', @$found), "] (mod 60 = ", modint($c, 60), ")";
}
