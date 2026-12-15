#!/usr/bin/perl
# A backward step of the system clock must not freeze the plugin's caches
# and throttles.
#
# The plugin remembers "checked at T" and skips work while "now - T" is
# under a TTL. With plain subtraction a clock stepped back by an hour made
# that difference about -3600, which is still under the TTL, so the skip
# held for an hour: pvestatd logged
#   Pre-flight: target ... recently verified (-3142s ago), skipping
# after the lifecycle clock-jump test.
#
# Covered here, with the wall clock under test control:
#   - _age_s: the helper every expiry check now goes through.
#   - The API result cache (_set_cache / _get_cached) end to end.
#   - _api_recently_down: a "down until" marker further ahead than the
#     backoff can only come from a clock step and must be discarded.
#
# Run with:  prove -v -I t/nvme/lib t/nvme/23-clock-step-back.t

use strict;
use warnings;

# Must be installed before the plugin is compiled, or its calls to time()
# bind to the builtin.
our $FAKE_NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { defined $main::FAKE_NOW ? $main::FAKE_NOW : CORE::time() };
}

use Test::More;
use FindBin;

my $PLUGIN = "$FindBin::Bin/../../TrueNASPlugin.pm";
unless (eval { require $PLUGIN; 1 }) {
    plan skip_all => "cannot load TrueNASPlugin.pm: $@";
}

my $PKG = 'PVE::Storage::Custom::TrueNASPlugin';
plan skip_all => "_age_s not found (unpatched tree?)" unless $PKG->can('_age_s');

my ($age, $set_cache, $get_cached, $recently_down);
{
    no strict 'refs';
    $age           = \&{"${PKG}::_age_s"};
    $set_cache     = \&{"${PKG}::_set_cache"};
    $get_cached    = \&{"${PKG}::_get_cached"};
    $recently_down = \&{"${PKG}::_api_recently_down"};
}

my $T = 1_800_000_000;

subtest '_age_s' => sub {
    is $age->($T - 30, $T), 30, 'stamp 30 s in the past -> 30';
    is $age->($T, $T),      0,  'stamp equal to now -> 0';
    cmp_ok $age->($T + 1, $T),    '>', 86400 * 365, 'stamp 1 s in the future -> expired';
    cmp_ok $age->($T + 3600, $T), '>', 86400 * 365, 'stamp 1 h in the future -> expired';
    cmp_ok $age->(undef, $T),     '>', 86400 * 365, 'no stamp -> expired';

    local $main::FAKE_NOW = $T;
    is $age->($T - 5), 5, 'now defaults to time()';
};

subtest 'API cache expires after a backward clock step' => sub {
    plan skip_all => "cache helpers not found" unless $set_cache && $get_cached;

    local $main::FAKE_NOW = $T;
    $set_cache->('clock-test', 'some.method', { v => 1 });
    is_deeply $get_cached->('clock-test', 'some.method', 60), { v => 1 },
        'control: fresh entry is served';

    $main::FAKE_NOW = $T + 59;
    ok defined $get_cached->('clock-test', 'some.method', 60),
        'control: still served just inside the TTL';

    $main::FAKE_NOW = $T + 61;
    ok !defined $get_cached->('clock-test', 'some.method', 60),
        'control: expired just past the TTL';

    # Entry stamped at T, then the clock goes back an hour.
    $main::FAKE_NOW = $T;
    $set_cache->('clock-test', 'some.method', { v => 2 });
    $main::FAKE_NOW = $T - 3600;
    ok !defined $get_cached->('clock-test', 'some.method', 60),
        'entry stamped in the future is treated as expired, not served for an hour';
};

subtest '_api_recently_down discards a marker a clock step left behind' => sub {
    plan skip_all => "_api_recently_down not found" unless $recently_down;
    my $seed = $PKG->can('_seed_api_down_marker');
    plan skip_all => "_seed_api_down_marker test hook not found" unless $seed;

    my $scfg = { tn_api_host => 'clock.test', tn_status_probe_backoff_s => 30 };

    local $main::FAKE_NOW = $T;
    $seed->($scfg, $T + 30);
    my $left = $recently_down->($scfg);
    ok defined($left) && $left > 0 && $left <= 30,
        'control: a marker within the backoff stands';

    # Marker set at T for T+30; clock then steps back an hour.
    $main::FAKE_NOW = $T - 3600;
    ok !defined $recently_down->($scfg),
        'marker further ahead than the backoff is discarded';
    $main::FAKE_NOW = $T;
    ok !defined $recently_down->($scfg),
        '...and stays discarded once the clock is back';
};

done_testing;
