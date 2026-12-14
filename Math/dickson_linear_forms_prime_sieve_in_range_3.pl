#!/usr/bin/perl

# Find all integers m in [A, B] (or the least m >= 1) such that every linear form
#
#   a_1*m + b_1,  a_2*m + b_2,  ...,  a_k*m + b_k
#
# is simultaneously prime (Dickson's conjecture / Schinzel's Hypothesis H).
#
# Method:
#   A prime p divides a_i*m + b_i only when m == -b_i/a_i (mod p).  The residues of m (mod p)
#   avoiding all k forbidden classes form the admissible set S_p of density |S_p|/p.
#
#   1. Wheel:   The CRT product of S_p for the most selective primes gives all admissible
#               residues r (mod M), M = prod(p), in sorted order.  On 64-bit Perl, residues
#               are packed into 8-byte words ('Q', M <= 2^62, up to 2^27 residues) or 16-byte
#               (hi, lo) pairs ('QQ') in radix 2^48 (2^62 < M < 2^108, up to 2^26 residues).
#               On 32-bit Perl, residues are packed into 4-byte words ('L', M <= 2^30, up to
#               2^25 residues), with bit tables handling all larger primes.
#   2. Tables:  The next most selective primes are grouped (Q = prod(p) <= 2^23) into bit tables
#               of Q/8 bytes, so one lookup `table[(q + r) mod Q]` filters an entire group,
#               with q = base mod Q updated incrementally each wheel period.
#   3. Test:    A cached, dynamically compiled scanner unrolls table lookups, tests native
#               forms directly with is_prime() (largest forms first), and pre-screens large
#               forms via reusable Math::GMPz scratch variables and Rmpz_probab_prime_p()
#               before exact primality testing.
#
# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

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
              NATIVE_INT_MAX   => (~0) >> 3,                                                      # 2^61 - 1 (64-bit) or 2^29 - 1 (32-bit)
              NATIVE_WHEEL_MAX => 1 << (IV_BITS - 2),                                             # 2^62 (64-bit) or 2^30 (32-bit)
              PAIR_WHEEL_MAX   => HAS_64BIT ? '324518553658426726783156020576256' : '0',          # 2^108
              MAX_WHEEL_NATIVE => HAS_64BIT ? (1 << 27)                           : (1 << 25),    # ~1 GB (64-bit) or ~128 MB (32-bit)
              MAX_WHEEL_PAIR   => HAS_64BIT ? (1 << 26)                           : 0,            # ~1 GB (64-bit)
              PACK_FMT         => HAS_64BIT ? 'Q'                                 : 'L',
              PACK_BYTES       => HAS_64BIT ? 8                                   : 4,
              PACK_SHIFT       => HAS_64BIT ? 3                                   : 2,
              MAX_TABLE_PERIOD => 1 << 23,                                                        # 1 MB bit-table ceiling
              MAX_TABLES       => 32,
              RADIX_BITS       => HAS_64BIT ? 48                    : 0,
              RADIX_MASK       => HAS_64BIT ? oct('0xFFFFFFFFFFFF') : 0,                          # 2^48 - 1 without 32-bit shift overflow
              RADIX_STR        => '281474976710656',                                              # 2^48
              CHUNK_RESIDUES   => 65_536,                                                         # Residues unpacked per batch
              TINY_RANGE_WIDTH => 24,
              MAX_CACHE_STATES => 16,
              MAX_CACHE_BYTES  => HAS_64BIT ? (1 << 30) : (1 << 27),                              # 1 GB (64-bit) or 128 MB (32-bit)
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

# Admissible residues S_p (mod p) and selectivity score for prime p, or undef if S_p == {0..p-1}.
sub prime_residues ($forms, $p) {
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

    return if $forbidden_cnt == 0;

    my @admissible = $forbidden_cnt == $p ? () : (grep { !$forbidden[$_] } 0 .. $p - 1);
    my $count      = scalar(@admissible);
    my $score      = $count == 0 ? 2e9 : $count == 1 ? 1e9 - $p : log($p / $count) / log($count);

    return {
            p        => $p,
            residues => \@admissible,
            score    => $score,
           };
}

# Lazily evaluate primes until the highest-scoring remaining prime entry is guaranteed optimal.
# With k forms, a prime p eliminates at most k residues (s >= p - k), bounding its score above
# by log(p / (p - k)) / log(p - k). Once that bound drops below ready[0]{score}, no larger
# prime can outrank ready[0].
sub next_prime_entry ($state) {
    my $forms  = $state->{forms};
    my $k      = scalar(@$forms);
    my $primes = $state->{primes};
    my $ready  = $state->{ready};

    while (1) {
        if ($state->{prime_idx} >= @$primes) {
            my $last_p = $primes->[-1] // 1;
            my $more   = primes($last_p + 1, $last_p * 2 + 1000);
            push @$primes, @$more if @$more;
        }

        if ($state->{prime_idx} < @$primes) {
            my $np        = $primes->[$state->{prime_idx}];
            my $max_score = $np <= $k + 1 ? 2e9 : log($np / ($np - $k)) / log($np - $k);

            if (!@$ready || $max_score > $ready->[0]{score}) {
                $state->{prime_idx}++;
                my $entry = prime_residues($forms, $np) or next;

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

# Create initial sieve state for a canonicalized list of coprime linear forms.
sub new_sieve ($forms) {
    my $bound  = nth_prime_upper(scalar(@$forms) * 8 + 256);
    my $primes = primes(2, $bound);

    return {
            forms        => $forms,
            primes       => $primes,
            prime_idx    => 0,
            ready        => [],
            table_pool   => [],
            wheel_primes => [],
            mod          => '1',
            mode         => 'native',
            residues_buf => pack(PACK_FMT, 0),
            residue_cnt  => 1,
            tables       => {},
           };
}

# Memory (bytes) held by a cached sieve's wheel buffer and bit tables.
sub sieve_bytes ($state) {
    my $bytes = length($state->{residues_buf});
    $bytes += length($_->[1]) for values %{$state->{tables}};
    return $bytes;
}

# Extend the packed CRT wheel with the most selective primes while candidate savings outweigh growth.
sub grow_wheel ($state, $width, $bounds_native) {
    my $k          = scalar(@{$state->{forms}});
    my $work_scale = $k >= 8 ? 16 + $k : 15;
    my $tpool      = $state->{table_pool};
    my $native_cap = $bounds_native ? NATIVE_INT_MAX : NATIVE_WHEEL_MAX;

    while ($state->{residue_cnt} > 0) {

        # Peek at the highest-scoring prime between deferred table_pool and the lazy prime stream.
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
        my ($p, $admissible) = @{$cand}{qw(p residues)};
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

        # CRT Sorted Bucketing:
        # Lifted residues have the form x = r + mod * t with 0 <= r < mod and 0 <= t < p.
        # Because r < mod, every residue with multiplier t precedes those with t + 1, and within
        # each bucket t, iterating r in ascending order emits x already sorted without sorting.
        # Solving r + mod * t == s_i (mod p) yields t = (s_i * mod^-1 - r * mod^-1) mod p.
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

# Build a bit-sieve table of period Q = prod(p): bit i is 1 iff (i mod p) is in S_p for all p in $group.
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

# Group post-wheel primes into compact bit tables while period Q <= 5 * expected_candidates.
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

# Direct scan without wheel construction for tiny intervals (W <= 24).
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
      CAND: for (my $m = $a_iv ; $m <= $b_iv ; $m++) {
            for my $form (@native) {
                is_prime($form->[0] * $m + $form->[1]) or next CAND;
            }
            push @sol, $m;
            last if defined($limit) && @sol >= $limit;
        }
    }
    else {
      CAND_BIG: for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            if (@native) {
                my $m_iv = 0 + "$m";
                for my $form (@native) {
                    is_prime($form->[0] * $m_iv + $form->[1]) or next CAND_BIG;
                }
            }
            is_solution($m, \@big) or next CAND_BIG;
            push @sol, $m;
            last if defined($limit) && @sol >= $limit;
        }
    }

    return \@sol;
}

# Compile and cache an in-place chunked period scanner for the given mode, table periods, and forms.
# Respects both Perl IV width (32/64-bit) and GMP `unsigned long` width (32/64-bit).
sub get_scanner ($mode, $is_native_scan, $periods, $native_forms, $big_forms) {
    state %scan_cache;
    my $scan_key = join('|', $mode, $is_native_scan ? 1 : 0, scalar(@$big_forms), join(',', @$periods), join(';', map { "$_->[0],$_->[1]" } @$native_forms),);
    return $scan_cache{$scan_key} if exists $scan_cache{$scan_key};

    my $native_checks = join("\n                ", map { "is_prime($_->[0] * \$m + ($_->[1])) or next;" } @$native_forms);

    my $big_block = '';
    if (@$big_forms) {
        my $nbig = scalar(@$big_forms);

        # In native mode:
        #   - On 32-bit Perl (r < 2^30) or 64-bit GMP (r < 2^62), $r always fits in C `unsigned long`.
        #   - On 64-bit Perl with 32-bit GMP (e.g. 64-bit Windows), $r > 0xFFFFFFFF must be split
        #     into two 32-bit `_ui` calls so `unsigned long` arguments never truncate.
        my $r_always_ui = !HAS_64BIT || HAS_64BIT_GMP;

        my $set_zr;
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

        my (@pre_lines, @exact_lines);
        for my $j (0 .. $nbig - 1) {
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
            push @exact_lines, "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); $addmul; " . "is_prime(Math::GMPz::Rmpz_get_str(\$z_t, 10)) or next;";
        }

        my $pre_code   = join("\n                ", @pre_lines);
        my $exact_code = join("\n                ", @exact_lines);
        my $needs_zr   = ($mode ne 'native' || !$is_native_scan) ? 1 : 0;

        if ($needs_zr) {
            $big_block = <<"BIG_WITH_ZR";
                $set_zr
                $pre_code
                $exact_code
BIG_WITH_ZR
        }
        elsif ($r_always_ui) {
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

    my $code;
    if ($mode eq 'native') {
        my $lookups = join("\n                ", map { "vec(\$tab[$_], (\$q[$_] + \$r) % $periods->[$_], 1) or next;" } 0 .. $#$periods);
        my $body    = $is_native_scan
          ? <<"BODY_NAT_M"
                    my \$m = \$base + \$r;
                    $native_checks
                    $big_block
BODY_NAT_M
          : <<"BODY_BIG_M";
                    $big_block
                    Math::GMPz::Rmpz_add(\$z_m, \$z_base, \$z_r);
                    my \$m = Math::GMPz::Rmpz_get_str(\$z_m, 10);
BODY_BIG_M

        $code = <<"SCAN_NATIVE";
        sub (\$buf_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$z_base, \$z_m, \$z_r, \$z_t, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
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
        my $lookups = join("\n                    ",
                           map { "vec(\$tab[$_], (\$q[$_] + (\$r_hi % $periods->[$_]) * \$r48[\$_] + (\$r_lo % $periods->[$_])) % $periods->[$_], 1) or next;" }
                             0 .. $#$periods);
        $code = <<"SCAN_PAIR";
        sub (\$buf_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$z_base, \$z_m, \$z_r, \$z_t, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
            my \@r48  = \@\$r48_ref;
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
                    $big_block
                    Math::GMPz::Rmpz_add(\$z_m, \$z_base, \$z_r);
                    my \$m = Math::GMPz::Rmpz_get_str(\$z_m, 10);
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

# Sorted arrayref of integers m in [A, B] such that a*m + b is prime for every [a, b] in $forms.
# When $limit is defined, stops once the smallest $limit solutions are found.
sub linear_form_primes_in_range ($A, $B, $forms, $limit = undef) {
    ($A, $B) = (addint($A, 0), addint($B, 0));

    if (defined($limit)) {
        $limit = addint($limit, 0);
        return [] if cmpint($limit, 0) <= 0;
        $limit = 0 + "$limit" if cmpint($limit, ~0) <= 0;
    }

    return [] if cmpint($A, $B) > 0 || !@$forms;

    my @forms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$forms;
    my @active;

    # 1. Reduce degenerate forms (a == 0 or gcd(a, b) > 1).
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
            return (cmpint($A, $m0) <= 0 && cmpint($m0, $B) <= 0 && is_solution($m0, \@forms)) ? [$m0] : [];
        }
        push @active, $form;
    }

    if (!@active) {
        my @all;
        for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            push @all, $m;
            last if defined($limit) && @all >= $limit;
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

    # 4. Partition forms into native-fitting vs. multi-precision, ordered largest-first
    #    so composite candidates fail on the fastest/largest test first.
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

    # 5. Exact exception set: a sieving prime p equal to a*m + b has m = (p - b)/a excluded
    #    from the wheel/tables, yet p itself is prime.
    my %exceptions;
    if (@$used) {
        my @used_sorted = sort { $a->{p} <=> $b->{p} } @$used;
        my ($p_min, $p_max) = ($used_sorted[0]{p}, $used_sorted[-1]{p});

        for my $form (@active) {
            my ($a, $b) = @$form;
            my $val_A = addint(mulint($a, $A), $b);
            my $val_B = addint(mulint($a, $B), $b);
            my ($lo_p, $hi_p) = cmpint($val_A, $val_B) <= 0 ? ($val_A, $val_B) : ($val_B, $val_A);

            next if cmpint($lo_p, $p_max) > 0 || cmpint($hi_p, $p_min) < 0;

            my $eff_min = cmpint($lo_p, $p_min) > 0 ? 0 + "$lo_p" : $p_min;
            my $eff_max = cmpint($hi_p, $p_max) < 0 ? 0 + "$hi_p" : $p_max;

            for my $entry (@used_sorted) {
                my $p = $entry->{p};
                next if $p < $eff_min;
                last if $p > $eff_max;
                my ($m, $rem) = divrem(subint($p, $b), $a);
                next if cmpint($rem, 0) != 0;
                $exceptions{$m} = $m if cmpint($m, $A) >= 0 && cmpint($m, $B) <= 0;
            }
        }
    }

    my @exc_sol = sort { cmpint($a, $b) } grep { is_solution($_, \@active) } values %exceptions;
    my $exc_idx = 0;
    my @sol;

    # 6. Scan wheel periods across [A, B], merging exceptions in sorted order.
    if ($len > 0) {
        my @r48_mod_Q = $mode eq 'pair' ? (map { modint(RADIX_STR, $_) } @$periods) : ();
        my $scan      = get_scanner($mode, $is_native_scan, $periods, \@native_forms, \@big_forms);
        my $buf_ref   = \$buf;

        my ($z_base, $z_m, $z_r, $z_t, @z_a, @z_ab);
        if (@big_forms) {
            $z_base = Math::GMPz::Rmpz_init_nobless();
            $z_m    = Math::GMPz::Rmpz_init_nobless();
            $z_r    = Math::GMPz::Rmpz_init_nobless();
            $z_t    = Math::GMPz::Rmpz_init_nobless();
            for my $j (0 .. $#big_forms) {
                $z_a[$j]  = Math::GMPz::Rmpz_init_nobless();
                $z_ab[$j] = Math::GMPz::Rmpz_init_nobless();
                Math::GMPz::Rmpz_set_str($z_a[$j], $big_forms[$j][0], 10);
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
                    Math::GMPz::Rmpz_set_str($z_base, $base, 10);
                    for my $j (0 .. $#big_forms) {
                        Math::GMPz::Rmpz_set_str($z_t, $big_forms[$j][1], 10);
                        Math::GMPz::Rmpz_mul($z_ab[$j], $z_a[$j], $z_base);
                        Math::GMPz::Rmpz_add($z_ab[$j], $z_ab[$j], $z_t);
                    }
                }

                my $base_arg = $is_native_scan ? (0 + "$base") : $base;
                $scan->($buf_ref, $lo, $hi, $base_arg, $tables, \@q, \@r48_mod_Q, $z_base, $z_m, $z_r, $z_t, \@z_a, \@z_ab, $on_match) and last;
            }

            $base = addint($base, $mod);
            for (my $j = 0 ; $j < $nQ ; $j++) {
                $q[$j] += $step_q[$j];
                $q[$j] -= $periods->[$j] if $q[$j] >= $periods->[$j];
            }
        }
    }

    while ($exc_idx < @exc_sol && (!defined($limit) || @sol < $limit)) {
        push @sol, $exc_sol[$exc_idx++];
    }

    return \@sol;
}

# Least m >= 1 such that all linear forms are prime (doubles search range while reusing wheel).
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

# Least Chernick's universal Carmichael number with n prime factors.
sub chernick_carmichael ($n) {
    my $v       = $n > 4 ? $n - 4 : 0;                                                                       # 2^v | m: substitute m = 2^v * m'
    my $scale   = powint(2, $v);
    my $forms   = [map { [mulint($_, $scale), 1] } (6, 12, map { mulint(9, powint(2, $_)) } 1 .. $n - 2)];
    my $m_prime = find_first($forms);
    return vecprod(map { addint(mulint($_->[0], $m_prime), 1) } @$forms);
}

# Reference brute-force implementation for tests.
sub brute ($A, $B, $forms) {
    my @forms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$forms;
    my ($m, $end, @sol) = (addint($A, 0), addint($B, 0));
    while (cmpint($m, $end) <= 0) {
        push @sol, $m if is_solution($m, \@forms);
        $m = addint($m, 1);
    }
    return \@sol;
}

# Allow library use via `require` or direct CLI query `script.pl A B a1,b1 [a2,b2 ...]`.
return 1 if caller;
if (@ARGV) {
    die "Usage: $0 A B a1,b1 [a2,b2 ...]\n" if @ARGV < 3;
    my ($A, $B, @specs) = @ARGV;
    my @forms = map { /\A([+-]?\d+),([+-]?\d+)\z/ ? [$1, $2] : die "Invalid form '$_'\n" } @specs;
    say $_ for @{linear_form_primes_in_range($A, $B, \@forms)};
    exit 0;
}

# ---------------------------------------------------------------------------
# Test Suite
# ---------------------------------------------------------------------------

# Basic linear polynomials & prime constellations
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
is_deeply(linear_form_primes_in_range(1, 500, [[17, 4], [15, -8], [19, 2]]),
          [5, 9, 11, 65, 75, 105, 125, 159, 191, 221, 231, 291, 341, 369, 419, 461, 471, 479]);
is_deeply(linear_form_primes_in_range(1, 500, [[17, 4], [15, +8], [19, 2]]), [5, 11, 45, 65, 105, 159, 161, 189, 221, 275, 291, 299, 431, 479]);

# Edge-case regression tests (large negative offset, constant forms, non-coprime forms)
is_deeply(linear_form_primes_in_range(1_000_000, 1_000_010, [[1, -1_000_000]]), [1_000_002, 1_000_003, 1_000_005, 1_000_007]);
is_deeply(linear_form_primes_in_range(600, 603, [[0, 2]]),                      [600, 601, 602, 603]);
is_deeply(linear_form_primes_in_range(600, 603, [[0, 4]]),                      []);
is_deeply(linear_form_primes_in_range(-5, 5, [[2, 4], [1, 2]]),                 []);
is_deeply(linear_form_primes_in_range(-5, 5, [[2, 4], [1, 3]]),                 [-1]);

# OEIS sequence verification
is_deeply([map { f($_, 1,  +1) } 1 .. 8], [1, 1, 2, 330,  10830, 25410,  512820,  512820]);                                                          # A088250
is_deeply([map { f($_, 1,  -1) } 1 .. 8], [3, 3, 4, 6,    6,     154770, 2894220, 2894220]);                                                         # A088651
is_deeply([map { f($_, 9,  +1) } 1 .. 8], [2, 2, 4, 170,  9860,  23450,  56980,   56980]);                                                           # A372238
is_deeply([map { f($_, 2,  -1) } 1 .. 8], [2, 2, 2, 3,    3,     77385,  1447110, 1447110]);                                                         # A124492
is_deeply([map { f($_, 2,  +1) } 1 .. 8], [1, 1, 1, 165,  5415,  12705,  256410,  256410]);                                                          # A071576
is_deeply([map { f($_, $_, +1) } 1 .. 8], [1, 1, 2, 765,  2166,  4235,   73260,   2780085]);
is_deeply([map { f($_, $_, -1) } 1 .. 8], [3, 2, 2, 3225, 18,    25795,  413460,  7505190]);
is_deeply([map { f($_, $_, -13) } 1 .. 6],                                 [15, 8, 6, 15, 24, 2800]);
is_deeply([map { f($_, $_, +13) } 1 .. 6],                                 [4, 12, 10, 90, 18, 40705]);
is_deeply([map { f($_, $_, -23) } 1 .. 6],                                 [25, 13, 10, 255, 6, 5]);
is_deeply([map { f($_, $_, +23) } 1 .. 6],                                 [6, 9, 10, 60, 48, 13300]);
is_deeply([map { f($_, 1, +23) } 1 .. 6],                                  [6, 18, 30, 210, 240, 79800]);
is_deeply([map { f($_, 1, -23) } 1 .. 8],                                  [25, 26, 30, 30, 30, 30, 142380, 1319010]);
is_deeply([map { f($_, 1, +101) } 1 .. 6],                                 [2, 6, 96, 180, 3990, 1683990]);
is_deeply([map { f($_, 1, -101) } 1 .. 6],                                 [103, 104, 104, 240, 3630, 78540]);
is_deeply(linear_form_primes_in_range(1, 1_000, [[2, 1], [4, 1], [6, 1]]), [1, 3, 18, 105, 135, 153, 165, 168, 300, 363, 585, 618, 648, 765, 828]);    # A124408
is_deeply(linear_form_primes_in_range(1, 10_000, [[2, 1], [4, 1], [6, 1], [8, 1]]),           [165, 765, 1530, 2130, 2475, 3420, 5415, 7695, 9060]);   # A124409
is_deeply(linear_form_primes_in_range(1, 100_000, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1]]), [5415, 12705, 13020, 44370, 82950, 98280]);              # A124410
is_deeply(linear_form_primes_in_range(1, 1_000_000, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1], [12, 1]]), [12705, 13020, 105525, 256410, 966840]);      # A124411

# Sieve-prime exceptions, impossible residues, and brute-force cross-checks
is_deeply(linear_form_primes_in_range(1, 100, [[1, 0], [1, 1]]), [2]);
is_deeply(linear_form_primes_in_range(1,   100, [[1,  0], [1,  2], [1, 6]]), brute( 1,  100, [[1,  0], [1,  2], [1, 6]]));
is_deeply(linear_form_primes_in_range(-50, 50,  [[-3, 7], [2, -1], [5, 4]]), brute(-50, 50,  [[-3, 7], [2, -1], [5, 4]]));

# Multi-precision offsets (a*m + b > 2^64, then m > 2^64)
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

# Deep wheel & bit-table cascade (10-15 forms)
is(f(10, 1, 1), '434491727670');
is(f(11, 1, 1), '1893245380950');
is_deeply(linear_form_primes_in_range('340282366920938463463374607431768211457', '340282366920938463463374607431768221456', [[1, 0], [1, 2]]),
          ['340282366920938463463374607431768213887', '340282366920938463463374607431768214757']);
is_deeply(linear_form_primes_in_range(1, 10_000, [[1, 0], [1, '340282366920938463463374607431768211456']]),
          [421, 463, 757, 1783, 3301, 3907, 4201, 5647, 6067, 6337, 7933, 7963, 9547]);
is_deeply(
          linear_form_primes_in_range(
                                      subint('78977932125503', 1_000_000),
                                      addint('78977932125503', 1_000_000),
                                      [[1, 0], map { [1, 4 * $_ * ($_ + 1)] } 1 .. 14]
                                     ),
          ['78977932125503']
         );
is_deeply(linear_form_primes_in_range(1, 1000, [[1, 1], [2, 1], [3, 1]], 3),                                                             [2, 6, 36]);
is_deeply(linear_form_primes_in_range(1, 20, [[1, 1]], 2),                                                                               [1, 2]);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, 1]], 0),                                                                             []);
is_deeply(linear_form_primes_in_range('10000000000000000000', '10000000000000001000', [[1, 0], map { [1, 4 * $_ * ($_ + 1)] } 1 .. 15]), []);

# Additional tests: boundary hits, negative ranges/coefficients, impossible obstructions,
# Cunningham chains, symmetric constellations, and two-limb ('pair') wheel expansion
is_deeply(linear_form_primes_in_range(10, 5, [[1, 1]]),                                     [], 'Empty when A > B');
is_deeply(linear_form_primes_in_range(1, 100, []),                                          [], 'Empty when form list is empty');
is_deeply(linear_form_primes_in_range(1, 100, [[1, 1]], -3),                                [], 'Empty when limit < 0');
is_deeply(linear_form_primes_in_range(1, 100, [[1, 0], [1, 1], [1, 2]]),                    [], 'Immediate wheel collapse when S_3 is empty');
is_deeply(linear_form_primes_in_range(6, 500, [[1, 0], [1, 6], [1, 12], [1, 18], [1, 24]]), [], 'Immediate wheel collapse when S_5 is empty');

# Exact endpoint hits (m = A and m = B) in both tiny-range and sieved modes
is_deeply(linear_form_primes_in_range(11, 17, [[1, 0], [1, 2]]),  [11, 17],                           'Exact endpoints in tiny range');
is_deeply(linear_form_primes_in_range(11, 107, [[1, 0], [1, 2]]), [11, 17, 29, 41, 59, 71, 101, 107], 'Exact endpoints in sieved range');
is_deeply(linear_form_primes_in_range(2, 11, [[1, 0], [1, 1]]),   [2],                                'Sieve-prime exception at exact lower bound');

# Form permutation invariance (tests canonical sieve caching)
is_deeply(
          linear_form_primes_in_range(1, 1000, [[3, 1], [1, 1], [2, 1]]),
          linear_form_primes_in_range(1, 1000, [[1, 1], [2, 1], [3, 1]]),
          'Form order invariance and canonical sieve cache reuse'
         );

# Negative ranges and negative leading coefficients (including forms crossing <= 0)
is_deeply(linear_form_primes_in_range(-300, -1,  [[-1, 0],  [-2, -1]]), brute(-300, -1,  [[-1, 0],  [-2, -1]]), 'Negative interval with negative coefficients');
is_deeply(linear_form_primes_in_range(1,    100, [[-1, 50], [ 1, 10]]), brute( 1,   100, [[-1, 50], [ 1, 10]]), 'Form crossing zero inside interval');
is_deeply(linear_form_primes_in_range('-1000000000000000000500', '-1000000000000000000000', [[-1, 0], [-1, 2]]),
          brute('-1000000000000000000500', '-1000000000000000000000', [[-1, 0], [-1, 2]]),
          'Large negative multi-precision bounds');

# Cunningham chains of the first and second kind
is_deeply(linear_form_primes_in_range(1, 2000, [[1, 0], [2, 1], [4, 3], [8, 7], [16, 15]]),
          brute(1, 2000, [[1, 0], [2, 1], [4, 3], [8, 7], [16, 15]]),
          'Cunningham chains of the first kind (length 5)');
is(find_first([[1, 0], [2, 1], [4, 3], [8, 7], [16, 15], [32, 31]]), 89, 'Least Cunningham chain of 1st kind of length 6');
is(find_first([[1, 0], [2, -1], [4, -3], [8, -7], [16, -15]]), 1531, 'Least Cunningham chain of 2nd kind of length 5');

# Symmetric prime constellations
is_deeply(linear_form_primes_in_range(10, 5000, [[1, -6], [1, -2], [1, 2], [1, 6]]),
          brute(10, 5000, [[1, -6], [1, -2], [1, 2], [1, 6]]),
          'Symmetric prime quadruplets (m-6, m-2, m+2, m+6)');
is_deeply(linear_form_primes_in_range(10, 10000, [[1, -8], [1, -6], [1, -2], [1, 2], [1, 6], [1, 8]]),
          brute(10, 10000, [[1, -8], [1, -6], [1, -2], [1, 2], [1, 6], [1, 8]]),
          'Symmetric prime sextuplets');

# Chernick universal Carmichael numbers (A033502)
is_deeply([map { chernick_carmichael($_) } 3 .. 5], ['1729', '63973', '26641259752490421121'], 'Least Chernick Carmichael numbers (n = 3..5)');

# Two-limb radix-2^48 ('pair') wheel expansion on 64-bit Perl (and 32-bit wheel + tables on 32-bit Perl)
{
    my $primorial_19 = 9699690;                                             # 2 * 3 * 5 * 7 * 11 * 13 * 17 * 19
    my $pair_forms   = [[1, 0], map { [1, $primorial_19 * $_] } 1 .. 20];
    my $A            = '10000000000000000000000';                           # 10^22
    my $B            = addint($A, 2000);
    is_deeply(linear_form_primes_in_range($A, $B, $pair_forms), brute($A, $B, $pair_forms), 'Multi-precision 21-form scan');
}

done_testing();

say "\n=> The least Chernick's \"universal form\" Carmichael number with n prime factors";
for my $n (3 .. 9) {
    say "a($n) = ", chernick_carmichael($n);
}

say "\n=> Smallest number k such that r*k + 1 is prime for all r = 1 to n";
for my $n (1 .. 11) {
    say "a($n) = ", f($n, 1, 1);
}
