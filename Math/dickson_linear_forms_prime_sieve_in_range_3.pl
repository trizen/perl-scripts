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
#               residues r (mod M), M = prod(p), in sorted order.  Residues are packed into
#               8-byte native words (M <= 2^62, up to 2^27 residues) or 16-byte (hi, lo) pairs
#               in radix 2^48 (2^62 < M < 2^108, up to 2^26 residues) using native arithmetic.
#   2. Tables:  the next most selective primes are grouped (Q = prod(p) <= 2^23) into bit tables of
#               Q/8 bytes, so one lookup `table[(q + r) mod Q]` filters a whole group at once,
#               with q = base mod Q updated incrementally per period.
#   3. Test:    a cached compiled scanner unrolls table lookups, checks native forms directly
#               with is_prime() (smallest forms first), and filters multi-precision forms via
#               pre-allocated Math::GMPz scratch variables and Rmpz_probab_prime_p() before exact
#               primality testing.
#
#   Prime residue sets S_p are computed lazily on demand by selectivity log(p/|S_p|) / log(|S_p|),
#   tiny ranges (W <= 24) bypass sieve construction, and an optional $limit parameter stops once
#   the smallest $limit solutions are found.
#
# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

use utf8;
use 5.036;
use ntheory qw(:all);
use Math::GMPz;
use Test::More tests => 58;

use constant {
              HAS_64BIT        => (~0 > 0xFFFFFFFF),
              NATIVE_M         => (~0 > 0xFFFFFFFF) ? (1 << 62) : 0,
              NATIVE_FORM      => (~0) >> 3,
              PAIR_M           => (~0 > 0xFFFFFFFF) ? '324518553658426726783156020576256' : 0,    # 2^108
              MAX_WHEEL_NATIVE => 1 << 27,                                                        # ~1 GB packed (8 B/res)
              MAX_WHEEL_PAIR   => 1 << 26,                                                        # ~1 GB packed (16 B/res)
              TABLE_SIZE       => 1 << 23,                                                        # maximum period Q of one sieve table
              MAX_TABLES       => 32,
              RADIX_MASK       => (1 << 48) - 1,
              RADIX_STR        => '281474976710656',                                              # 2^48
             };

# Index of the first element >= x in the packed (or big-int array) wheel buffer R.
sub lower_bound ($R_ref, $R_len, $mode, $x, $M) {
    return 0      if $R_len == 0 || cmpint($x, 0) <= 0;
    return $R_len if cmpint($x, $M) >= 0;

    my ($lo, $hi) = (0, $R_len);

    if ($mode eq 'native') {
        my $x_iv = 0 + "$x";
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            my $v   = unpack('Q', substr($$R_ref, $mid << 3, 8));
            $v < $x_iv ? ($lo = $mid + 1) : ($hi = $mid);
        }
    }
    elsif ($mode eq 'pair') {
        my ($xh, $xl) = divrem($x, RADIX_STR);
        my ($x_hi, $x_lo) = (0 + "$xh", 0 + "$xl");
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            my ($v_hi, $v_lo) = unpack('QQ', substr($$R_ref, $mid << 4, 16));
            ($v_hi < $x_hi || ($v_hi == $x_hi && $v_lo < $x_lo)) ? ($lo = $mid + 1) : ($hi = $mid);
        }
    }
    else {
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            cmpint($R_ref->[$mid], $x) < 0 ? ($lo = $mid + 1) : ($hi = $mid);
        }
    }

    return $lo;
}

# Admissible residues S_p (mod p) and selectivity score for prime p, or undef if S_p == {0..p-1}.
sub prime_residues ($forms, $p) {
    my @bad;
    my $bad_cnt = 0;

    for my $f (@$forms) {
        my $a = modint($f->[0], $p) or next;
        my $b = modint($f->[1], $p);
        my $r = mulmod($p - $b, invmod($a, $p), $p);    # m == -b/a (mod p)
        if (!$bad[$r]) {
            $bad[$r] = 1;
            $bad_cnt++;
            last if $bad_cnt == $p;
        }
    }

    return if $bad_cnt == 0;

    my @S     = $bad_cnt == $p ? () : (grep { !$bad[$_] } 0 .. $p - 1);
    my $s     = scalar(@S);
    my $score = $s == 0 ? 2e9 : $s == 1 ? 1e9 - $p : log($p / $s) / log($s);

    return [$p, \@S, $score];
}

# Lazily evaluate primes until the next most selective prime entry is known.
sub next_prime_entry ($st) {
    my $forms  = $st->{forms};
    my $k      = scalar(@$forms);
    my $primes = $st->{primes};
    my $ready  = $st->{ready};

    while (1) {
        if ($st->{p_idx} >= @$primes) {
            my $last_p = $primes->[-1] // 1;
            my $more   = primes($last_p + 1, $last_p * 2 + 1000);
            push @$primes, @$more if @$more;
        }

        if ($st->{p_idx} < @$primes) {
            my $np        = $primes->[$st->{p_idx}];
            my $max_score = $np <= $k + 1 ? 2e9 : log($np / ($np - $k)) / log($np - $k);

            if (!@$ready || $max_score > $ready->[0][2]) {
                $st->{p_idx}++;
                my $entry = prime_residues($forms, $np) or next;

                # Insert into @$ready maintaining descending score order.
                my ($lo, $hi) = (0, scalar(@$ready));
                while ($lo < $hi) {
                    my $mid = ($lo + $hi) >> 1;
                    $ready->[$mid][2] >= $entry->[2] ? ($lo = $mid + 1) : ($hi = $mid);
                }
                splice(@$ready, $lo, 0, $entry);
                next;
            }
        }

        return shift(@$ready);
    }
}

# Sieve state for a set of coprime forms, storing packed CRT wheel residues in R_buf.
sub new_sieve ($forms) {
    my $bound  = nth_prime_upper(scalar(@$forms) * 8 + 256);
    my $primes = primes(2, $bound);

    return {
            forms        => $forms,
            primes       => $primes,
            p_idx        => 0,
            ready        => [],
            table_pool   => [],
            wheel_primes => [],
            M            => '1',
            mode         => HAS_64BIT ? 'native' : 'big',
            R_buf        => (HAS_64BIT ? pack('Q', 0) : ['0']),
            R_len        => 1,
            tab          => {},
           };
}

# Extend the packed CRT wheel with the next most selective prime while savings outweigh growth.
sub grow_wheel ($st, $W) {
    my $k          = scalar(@{$st->{forms}});
    my $work_scale = $k >= 8 ? 16 + $k : 15;
    my $tpool      = $st->{table_pool};

    while ($st->{R_len} > 0) {

        # Peek at best candidate prime between table_pool and lazy prime stream.
        my $from_tpool = 0;
        my $cand;
        if (@$tpool) {
            my $next_lazy = next_prime_entry($st);
            if (!defined($next_lazy) || $tpool->[0][2] >= $next_lazy->[2]) {
                unshift(@{$st->{ready}}, $next_lazy) if defined($next_lazy);
                $cand       = $tpool->[0];
                $from_tpool = 1;
            }
            else {
                $cand = $next_lazy;
            }
        }
        else {
            $cand = next_prime_entry($st) // last;
        }

        my ($p, $S) = @$cand;
        my ($M, $R_len, $s) = ($st->{M}, $st->{R_len}, scalar(@$S));
        my $new_R_len = $R_len * $s;
        my $new_M     = mulint($M, $p);

        if ($s == 0) {
            shift(@$tpool) if $from_tpool;
            push @{$st->{wheel_primes}}, $cand;
            @$st{qw(R_buf R_len M tab)} = ('', 0, $new_M, {});
            last;
        }

        my $target_mode;
        if (HAS_64BIT && cmpint($new_M, NATIVE_M) <= 0) {
            if ($new_R_len > MAX_WHEEL_NATIVE) {
                unshift(@{$st->{ready}}, $cand) unless $from_tpool;
                last;
            }
            $target_mode = 'native';
        }
        elsif (HAS_64BIT && cmpint($new_M, PAIR_M) < 0) {
            if ($new_R_len > MAX_WHEEL_PAIR) {
                unshift(@{$st->{ready}}, $cand) unless $from_tpool;
                last;
            }
            $target_mode = 'pair';
        }
        else {
            unshift(@{$st->{ready}}, $cand) unless $from_tpool;
            last;
        }

        if (cmpint(mulint($M, $p * $s), mulint($W, $work_scale * ($p - $s))) >= 0) {
            unshift(@{$st->{ready}}, $cand) unless $from_tpool;
            last;
        }

        shift(@$tpool) if $from_tpool;
        push @{$st->{wheel_primes}}, $cand;

        # CRT lift: x = r + M*t lies in S_p (mod p) iff t == (s - r)/M == sigma_s - rho_r (mod p).
        # Bucketing by t in 0..p-1 yields the lifted residues already in sorted order.
        my $Minv  = invmod(modint($M, $p), $p);
        my @sigma = map { mulmod($_, $Minv, $p) } @$S;
        my @T     = map {
            my $rho = $_;
            [sort { $a <=> $b } map { ($_ - $rho) % $p } @sigma]
        } 0 .. $p - 1;

        my @bucket = ('') x $p;
        my $R_buf  = $st->{R_buf};

        if ($st->{mode} eq 'native' && $target_mode eq 'native') {
            my $M_iv = 0 + "$M";
            my @Mt   = map { $M_iv * $_ } 0 .. $p - 1;
            my $len  = length($R_buf);

            for (my $off = 0 ; $off < $len ; $off += 524288) {
                for my $r (unpack('Q*', substr($R_buf, $off, 524288))) {
                    my $rho = (($r % $p) * $Minv) % $p;
                    for my $t (@{$T[$rho]}) {
                        $bucket[$t] .= pack('Q', $r + $Mt[$t]);
                    }
                }
            }
        }
        elsif ($st->{mode} eq 'native' && $target_mode eq 'pair') {
            my $M_iv = 0 + "$M";
            my ($M_hi, $M_lo) = ($M_iv >> 48, $M_iv & RADIX_MASK);
            my (@Mt_hi, @Mt_lo);
            my ($ahi, $alo) = (0, 0);

            for my $t (0 .. $p - 1) {
                ($Mt_hi[$t], $Mt_lo[$t]) = ($ahi, $alo);
                $alo += $M_lo;
                $ahi += $M_hi + ($alo >> 48);
                $alo &= RADIX_MASK;
            }

            my $len = length($R_buf);
            for (my $off = 0 ; $off < $len ; $off += 524288) {
                for my $r (unpack('Q*', substr($R_buf, $off, 524288))) {
                    my ($r_hi, $r_lo) = ($r >> 48, $r & RADIX_MASK);
                    my $rho = (($r % $p) * $Minv) % $p;
                    for my $t (@{$T[$rho]}) {
                        my $nlo = $r_lo + $Mt_lo[$t];
                        my $nhi = $r_hi + $Mt_hi[$t] + ($nlo >> 48);
                        $bucket[$t] .= pack('QQ', $nhi, $nlo & RADIX_MASK);
                    }
                }
            }
        }
        else {
            # pair -> pair (radix 2^48)
            my ($Mh, $Ml) = divrem($M, RADIX_STR);
            my ($M_hi, $M_lo) = (0 + "$Mh", 0 + "$Ml");
            my (@Mt_hi, @Mt_lo);
            my ($ahi, $alo) = (0, 0);

            for my $t (0 .. $p - 1) {
                ($Mt_hi[$t], $Mt_lo[$t]) = ($ahi, $alo);
                $alo += $M_lo;
                $ahi += $M_hi + ($alo >> 48);
                $alo &= RADIX_MASK;
            }

            my $r48_mod_p = (1 << 48) % $p;
            my $len       = length($R_buf);
            for (my $off = 0 ; $off < $len ; $off += 1048576) {
                my @vals = unpack('Q*', substr($R_buf, $off, 1048576));
                for (my $i = 0 ; $i < @vals ; $i += 2) {
                    my ($r_hi, $r_lo) = ($vals[$i], $vals[$i + 1]);
                    my $rho = (((($r_hi % $p) * $r48_mod_p + ($r_lo % $p)) % $p) * $Minv) % $p;
                    for my $t (@{$T[$rho]}) {
                        my $nlo = $r_lo + $Mt_lo[$t];
                        my $nhi = $r_hi + $Mt_hi[$t] + ($nlo >> 48);
                        $bucket[$t] .= pack('QQ', $nhi, $nlo & RADIX_MASK);
                    }
                }
            }
        }

        $R_buf = '';
        @$st{qw(R_buf R_len M mode tab)} = (join('', @bucket), $new_R_len, $new_M, $target_mode, {});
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
        $tab = defined($tab) ? ($tab &. $t) : $t;
    }
    return [$Q, pack('b*', $tab)];
}

# Group the next most selective primes into bit-sieve tables while table size <= 5 * candidates.
sub build_tables ($st, $W) {
    my ($M, $R_len) = @$st{qw(M R_len)};
    my @used = @{$st->{wheel_primes}};
    return ([], [], \@used) if $R_len == 0;

    my $cand  = (0 + "$W") * $R_len / (0 + "$M");
    my $tpool = $st->{table_pool};
    my $idx   = 0;
    my (@Q, @tab);

    while (@tab < MAX_TABLES) {
        my $Qmax = $cand * 5;
        $Qmax = TABLE_SIZE if $Qmax > TABLE_SIZE;

        my ($Qg, $pass, @group) = (1, 1);
        while (1) {
            if ($idx >= @$tpool) {
                my $next = next_prime_entry($st) // last;
                push @$tpool, $next;
            }
            my $g = $tpool->[$idx];
            last if $Qg * $g->[0] > $Qmax;
            $idx++;
            push @group, $g;
            $Qg   *= $g->[0];
            $pass *= @{$g->[1]} / $g->[0];
        }

        last if !@group || $pass > 0.9;

        my $t = ($st->{tab}{join(',', map { $_->[0] } @group)} //= make_table(\@group));
        push @Q,    $t->[0];
        push @tab,  $t->[1];
        push @used, @group;
        $cand *= $pass;
    }

    return (\@Q, \@tab, \@used);
}

# True iff a*m + b is prime for every [a, b] in $forms.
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

# Direct scan without wheel construction for tiny intervals (W <= 24).
sub tiny_range ($A, $B, $active, $mnative, $mmax, $limit) {
    my @sorted = sort { cmpint(absint($a->[0]), absint($b->[0])) || cmpint(absint($a->[1]), absint($b->[1])) } @$active;

    my (@native, @big);
    for my $f (@sorted) {
        my ($a, $b) = @$f;
        if (   $mnative
            && cmpint(absint($a), NATIVE_FORM) <= 0
            && cmpint(absint($b), NATIVE_FORM) <= 0
            && ($mmax == 0 || cmpint(absint($a), divint(subint(NATIVE_FORM, absint($b)), $mmax)) <= 0)) {
            push @native, [0 + "$a", 0 + "$b"];
        }
        else {
            push @big, $f;
        }
    }

    my @sol;
    if ($mnative && !@big) {
        my ($a_iv, $b_iv) = (0 + "$A", 0 + "$B");
      CAND: for (my $m = $a_iv ; $m <= $b_iv ; $m++) {
            for my $f (@native) {
                is_prime($f->[0] * $m + $f->[1]) or next CAND;
            }
            push @sol, $m;
            last if defined($limit) && @sol >= $limit;
        }
    }
    else {
      CAND_BIG: for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            if (@native) {
                my $m_iv = 0 + "$m";
                for my $f (@native) {
                    is_prime($f->[0] * $m_iv + $f->[1]) or next CAND_BIG;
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
sub get_scanner ($mode, $mnative, $Q, $native, $big) {
    state %scan_cache;
    my $scan_key = join(
        '|',
        $mode,
        $mnative ? 1 : 0,
        scalar(@$big),
        join(',', @$Q),
        join(';', map { "$_->[0],$_->[1]" } @$native),
    );
    return $scan_cache{$scan_key} if exists $scan_cache{$scan_key};

    my $native_checks = join("\n                ", map { "is_prime($_->[0] * \$m + ($_->[1])) or next;" } reverse(@$native));

    my $big_block = '';
    if (@$big) {
        my $nbig = scalar(@$big);
        my $set_zr;
        if ($mode eq 'native') {
            $set_zr = <<'ZR_NAT';
                if ($r <= 0xFFFFFFFF) {
                    Math::GMPz::Rmpz_set_ui($z_r, $r);
                }
                else {
                    Math::GMPz::Rmpz_set_ui($z_r, $r >> 32);
                    Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 32);
                    Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r & 0xFFFFFFFF);
                }
ZR_NAT
        }
        elsif ($mode eq 'pair') {
            $set_zr = <<'ZR_PAIR';
                Math::GMPz::Rmpz_set_ui($z_r, $r_hi >> 32);
                Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 32);
                Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_hi & 0xFFFFFFFF);
                Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 32);
                Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_lo >> 16);
                Math::GMPz::Rmpz_mul_2exp($z_r, $z_r, 16);
                Math::GMPz::Rmpz_add_ui($z_r, $z_r, $r_lo & 0xFFFF);
ZR_PAIR
        }
        else {
            $set_zr = '                Math::GMPz::Rmpz_set_str($z_r, $r, 10);' . "\n";
        }

        my (@pre_lines, @exact_lines);
        for my $j (0 .. $nbig - 1) {
            if ($mode eq 'native') {
                push @pre_lines,
                  "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); "
                  . "(\$r <= 0xFFFFFFFF ? Math::GMPz::Rmpz_addmul_ui(\$z_t, \$z_a[$j], \$r) : Math::GMPz::Rmpz_addmul(\$z_t, \$z_a[$j], \$z_r)); "
                  . "Math::GMPz::Rmpz_sgn(\$z_t) > 0 && Math::GMPz::Rmpz_probab_prime_p(\$z_t, 1) > 0 or next;";
                push @exact_lines,
                  "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); "
                  . "(\$r <= 0xFFFFFFFF ? Math::GMPz::Rmpz_addmul_ui(\$z_t, \$z_a[$j], \$r) : Math::GMPz::Rmpz_addmul(\$z_t, \$z_a[$j], \$z_r)); "
                  . "is_prime(Math::GMPz::Rmpz_get_str(\$z_t, 10)) or next;";
            }
            else {
                push @pre_lines,
                  "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); "
                  . "Math::GMPz::Rmpz_addmul(\$z_t, \$z_a[$j], \$z_r); "
                  . "Math::GMPz::Rmpz_sgn(\$z_t) > 0 && Math::GMPz::Rmpz_probab_prime_p(\$z_t, 1) > 0 or next;";
                push @exact_lines,
                  "Math::GMPz::Rmpz_set(\$z_t, \$z_ab[$j]); "
                  . "Math::GMPz::Rmpz_addmul(\$z_t, \$z_a[$j], \$z_r); "
                  . "is_prime(Math::GMPz::Rmpz_get_str(\$z_t, 10)) or next;";
            }
        }

        my $pre_code   = join("\n                ", @pre_lines);
        my $exact_code = join("\n                ", @exact_lines);
        my $needs_zr   = ($mode ne 'native' || !$mnative) ? 1 : 0;

        $big_block = $needs_zr
          ? <<"BIG_WITH_ZR"
                $set_zr
                $pre_code
                $exact_code
BIG_WITH_ZR
          : <<"BIG_COND_ZR";
                if (\$r > 0xFFFFFFFF) {
                    Math::GMPz::Rmpz_set_ui(\$z_r, \$r >> 32);
                    Math::GMPz::Rmpz_mul_2exp(\$z_r, \$z_r, 32);
                    Math::GMPz::Rmpz_add_ui(\$z_r, \$z_r, \$r & 0xFFFFFFFF);
                }
                $pre_code
                $exact_code
BIG_COND_ZR
    }

    my $code;
    if ($mode eq 'native') {
        my $lookups = join("\n                ", map { "vec(\$tab[$_], (\$q[$_] + \$r) % $Q->[$_], 1) or next;" } 0 .. $#$Q);
        my $body    = $mnative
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
        sub (\$R_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$z_base, \$z_m, \$z_r, \$z_t, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
            my \@z_a  = \@\$za_ref;
            my \@z_ab = \@\$zab_ref;

            my \$off = \$lo << 3;
            my \$end = \$hi << 3;
            while (\$off < \$end) {
                my \$take = \$end - \$off;
                \$take = 524288 if \$take > 524288;
                for my \$r (unpack('Q*', substr(\$\$R_ref, \$off, \$take))) {
                    $lookups
$body                    \$on_match->(\$m) and return 1;
                }
                \$off += \$take;
            }
            return 0;
        }
SCAN_NATIVE
    }
    elsif ($mode eq 'pair') {
        my $lookups = join(
            "\n                    ",
            map {
                "vec(\$tab[$_], (\$q[$_] + (\$r_hi % $Q->[$_]) * \$r48[\$_] + (\$r_lo % $Q->[$_])) % $Q->[$_], 1) or next;"
              } 0 .. $#$Q
        );
        $code = <<"SCAN_PAIR";
        sub (\$R_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$z_base, \$z_m, \$z_r, \$z_t, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
            my \@r48  = \@\$r48_ref;
            my \@z_a  = \@\$za_ref;
            my \@z_ab = \@\$zab_ref;

            my \$off = \$lo << 4;
            my \$end = \$hi << 4;
            while (\$off < \$end) {
                my \$take = \$end - \$off;
                \$take = 1048576 if \$take > 1048576;
                my \@vals = unpack('Q*', substr(\$\$R_ref, \$off, \$take));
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
    else {
        my $lookups = join("\n                ", map { "vec(\$tab[$_], (\$q[$_] + modint(\$r, $Q->[$_])) % $Q->[$_], 1) or next;" } 0 .. $#$Q);
        $code = <<"SCAN_BIG";
        sub (\$R_ref, \$lo, \$hi, \$base, \$tab_ref, \$q_ref, \$r48_ref, \$z_base, \$z_m, \$z_r, \$z_t, \$za_ref, \$zab_ref, \$on_match) {
            my \@tab  = \@\$tab_ref;
            my \@q    = \@\$q_ref;
            my \@z_a  = \@\$za_ref;
            my \@z_ab = \@\$zab_ref;

            for (my \$i = \$lo ; \$i < \$hi ; \$i++) {
                my \$r = \$R_ref->[\$i];
                $lookups
                $big_block
                Math::GMPz::Rmpz_add(\$z_m, \$z_base, \$z_r);
                my \$m = Math::GMPz::Rmpz_get_str(\$z_m, 10);
                \$on_match->(\$m) and return 1;
            }
            return 0;
        }
SCAN_BIG
    }

    my $fn = eval $code // die $@;
    %scan_cache = () if keys(%scan_cache) >= 128;
    return ($scan_cache{$scan_key} = $fn);
}

# Sorted list of integers m in [A, B] such that a*m + b is prime for every [a, b] in $terms.
# When $limit is defined, returns at most the smallest $limit solutions.
sub linear_form_primes_in_range ($A, $B, $terms, $limit = undef) {
    ($A, $B) = (addint($A, 0), addint($B, 0));

    if (defined($limit)) {
        $limit = addint($limit, 0);
        return [] if cmpint($limit, 0) <= 0;
        $limit = 0 + "$limit" if cmpint($limit, ~0) <= 0;
    }

    return [] if cmpint($A, $B) > 0 || !@$terms;

    my @terms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$terms;
    my @active;

    # Reduce degenerate forms (a == 0 or gcd(a, b) > 1).
    for my $t (@terms) {
        my ($a, $b) = @$t;
        if (cmpint($a, 0) == 0) {
            return [] if !is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if (cmpint($g, 1) > 0) {
            my ($m0, $rem) = divrem(subint($g, $b), $a);
            return [] if cmpint($rem, 0) != 0;
            return (cmpint($A, $m0) <= 0 && cmpint($m0, $B) <= 0 && is_solution($m0, \@terms)) ? [$m0] : [];
        }
        push @active, $t;
    }

    if (!@active) {
        my @all;
        for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            push @all, $m;
            last if defined($limit) && @all >= $limit;
        }
        return \@all;
    }

    my $W = addint(subint($B, $A), 1);

    my $bounds_native = (cmpint(absint($A), NATIVE_FORM) <= 0 && cmpint(absint($B), NATIVE_FORM) <= 0);
    my $mmax          = $bounds_native ? (cmpint(absint($A), absint($B)) > 0 ? absint($A) : absint($B)) : 0;

    # Tiny-range shortcut for small range.
    return tiny_range($A, $B, \@active, $bounds_native, $mmax, $limit) if cmpint($W, 24) <= 0;

    # Canonicalize form ordering so equivalent form sets share cached sieves.
    @active = sort { cmpint(absint($a->[0]), absint($b->[0])) || cmpint(absint($a->[1]), absint($b->[1])) } @active;

    state %sieve_cache;
    state @sieve_order;
    my $k  = join(';', map { "$_->[0],$_->[1]" } @active);
    my $st = $sieve_cache{$k};
    if (!defined($st)) {
        delete $sieve_cache{shift(@sieve_order)} if @sieve_order >= 16;
        $st = $sieve_cache{$k} = new_sieve(\@active);
        push @sieve_order, $k;
    }

    grow_wheel($st, $W);
    my ($M, $mode, $R_buf, $R_len) = @$st{qw(M mode R_buf R_len)};
    my ($Q, $tab, $used) = build_tables($st, $W);

    # Partition forms into native (< NATIVE_FORM) and multi-precision, smallest first.
    my $rnative = ($mode eq 'native');
    my $mnative = $rnative && $bounds_native;

    my (@native, @big);
    for my $f (@active) {
        my ($a, $b) = @$f;
        if (   $mnative
            && cmpint(absint($a), NATIVE_FORM) <= 0
            && cmpint(absint($b), NATIVE_FORM) <= 0
            && ($mmax == 0 || cmpint(absint($a), divint(subint(NATIVE_FORM, absint($b)), $mmax)) <= 0)) {
            push @native, $f;
        }
        else {
            push @big, $f;
        }
    }

    # Exact exception set: sieved primes p equal to a*m + b, skipping forms whose m-range misses [A, B].
    my %exc;
    if (@$used) {
        my @used_sorted = sort { $a->[0] <=> $b->[0] } @$used;
        my ($p_min, $p_max) = ($used_sorted[0][0], $used_sorted[-1][0]);

        for my $f (@active) {
            my ($a, $b) = @$f;
            my $vA = addint(mulint($a, $A), $b);
            my $vB = addint(mulint($a, $B), $b);
            my ($lo_p, $hi_p) = cmpint($vA, $vB) <= 0 ? ($vA, $vB) : ($vB, $vA);

            next if cmpint($lo_p, $p_max) > 0 || cmpint($hi_p, $p_min) < 0;

            my $eff_min = cmpint($lo_p, $p_min) > 0 ? 0 + "$lo_p" : $p_min;
            my $eff_max = cmpint($hi_p, $p_max) < 0 ? 0 + "$hi_p" : $p_max;

            for my $item (@used_sorted) {
                my $p = $item->[0];
                next if $p < $eff_min;
                last if $p > $eff_max;
                my ($m, $rem) = divrem(subint($p, $b), $a);
                next if cmpint($rem, 0) != 0;
                $exc{$m} = $m if cmpint($m, $A) >= 0 && cmpint($m, $B) <= 0;
            }
        }
    }

    my @exc_sol = sort { cmpint($a, $b) } grep { is_solution($_, \@active) } values %exc;
    my $ei      = 0;
    my @sol;

    if ($R_len > 0) {
        my @r48_mod_Q = $mode eq 'pair' ? (map { (1 << 48) % $_ } @$Q) : ();
        my $scan      = get_scanner($mode, $mnative, $Q, \@native, \@big);
        my $R_ref     = ref($R_buf) ? $R_buf : \$R_buf;

        # Pre-allocate Math::GMPz scratch objects once per call.
        my ($z_base, $z_m, $z_r, $z_t, @z_a, @z_ab);
        if (@big) {
            $z_base = Math::GMPz::Rmpz_init_nobless();
            $z_m    = Math::GMPz::Rmpz_init_nobless();
            $z_r    = Math::GMPz::Rmpz_init_nobless();
            $z_t    = Math::GMPz::Rmpz_init_nobless();
            for my $j (0 .. $#big) {
                $z_a[$j]  = Math::GMPz::Rmpz_init_nobless();
                $z_ab[$j] = Math::GMPz::Rmpz_init_nobless();
                Math::GMPz::Rmpz_set_str($z_a[$j], $big[$j][0], 10);
            }
        }

        my $on_match = sub ($m) {
            while ($ei < @exc_sol && cmpint($exc_sol[$ei], $m) < 0) {
                push @sol, $exc_sol[$ei++];
                return 1 if defined($limit) && @sol >= $limit;
            }
            push @sol, $m;
            return (defined($limit) && @sol >= $limit) ? 1 : 0;
        };

        my $rem  = modint($A, $M);
        my $base = subint($A, $rem);

        my @q      = map { modint($base, $_) } @$Q;
        my @step_q = map { modint($M,    $_) } @$Q;
        my $nQ     = scalar(@$Q);

        while (cmpint($base, $B) <= 0) {
            while ($ei < @exc_sol && cmpint($exc_sol[$ei], $base) <= 0) {
                push @sol, $exc_sol[$ei++];
                last if defined($limit) && @sol >= $limit;
            }
            last if defined($limit) && @sol >= $limit;

            my $lo = cmpint($base,             $A) < 0 ? lower_bound($R_ref, $R_len, $mode, subint($A, $base),            $M) : 0;
            my $hi = cmpint(subint($B, $base), $M) < 0 ? lower_bound($R_ref, $R_len, $mode, addint(subint($B, $base), 1), $M) : $R_len;

            if ($lo < $hi) {
                if (@big) {
                    Math::GMPz::Rmpz_set_str($z_base, $base, 10);
                    for my $j (0 .. $#big) {
                        Math::GMPz::Rmpz_set_str($z_t, $big[$j][1], 10);
                        Math::GMPz::Rmpz_mul($z_ab[$j], $z_a[$j], $z_base);
                        Math::GMPz::Rmpz_add($z_ab[$j], $z_ab[$j], $z_t);
                    }
                }

                my $base_arg = $mnative ? (0 + "$base") : $base;
                $scan->($R_ref, $lo, $hi, $base_arg, $tab, \@q, \@r48_mod_Q, $z_base, $z_m, $z_r, $z_t, \@z_a, \@z_ab, $on_match) and last;
            }

            $base = addint($base, $M);
            for (my $j = 0 ; $j < $nQ ; $j++) {
                $q[$j] += $step_q[$j];
                $q[$j] -= $Q->[$j] if $q[$j] >= $Q->[$j];
            }
        }
    }

    while ($ei < @exc_sol && (!defined($limit) || @sol < $limit)) {
        push @sol, $exc_sol[$ei++];
    }

    return \@sol;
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

# Additional tests for 2^128 offsets, >14 forms, $limit argument, and tiny-range shortcut
is_deeply(
    linear_form_primes_in_range('340282366920938463463374607431768211457', '340282366920938463463374607431768221456', [[1, 0], [1, 2]]),
    ['340282366920938463463374607431768213887', '340282366920938463463374607431768214757']
);
is_deeply(
    linear_form_primes_in_range(1, 10000, [[1, 0], [1, '340282366920938463463374607431768211456']]),
    [421, 463, 757, 1783, 3301, 3907, 4201, 5647, 6067, 6337, 7933, 7963, 9547]
);
is_deeply(
    linear_form_primes_in_range(78977932125503 - 1e6, 78977932125503 + 1e6, [[1, 0], map { [1, 4 * $_ * ($_ + 1)] } 1 .. 14]),
    [78977932125503]
);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, 1], [2, 1], [3, 1]], 3), [2, 6, 36]);
is_deeply(linear_form_primes_in_range(1, 20, [[1, 1]], 2), [1, 2]);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, 1]], 0), []);
is_deeply(
    linear_form_primes_in_range('10000000000000000000', '10000000000000001000', [[1, 0], map { [1, 4 * $_ * ($_ + 1)] } 1 .. 15]),
    []
);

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
