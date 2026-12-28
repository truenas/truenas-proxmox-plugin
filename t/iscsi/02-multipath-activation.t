#!/usr/bin/perl
# iSCSI multipath activation (#174, #175).
#
#   #175  tn_use_multipath has default 1 and the Add Storage dialog shows it
#         ticked, but PVE writes no line for a default, and most of the code
#         read the raw value as "off". With multipath on, activation also
#         handed QEMU a lone SCSI path whenever no multipath map existed.
#   #174  One unreachable portal aborted iSCSI login, so a volume could not
#         be activated while either path was down.
#
# Covered without a TrueNAS or a real initiator: the portal probe, multipath
# and the sysfs map lookup are replaced with stubs, and the clock is faked
# so the bounded map wait takes no real time.
#
# Run with:  prove -v -I t/iscsi/lib t/iscsi/02-multipath-activation.t

use strict;
use warnings;

our $NOW;
BEGIN {
    $NOW = 1_800_000_000;
    *CORE::GLOBAL::time = sub () { $main::NOW };
}

use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;

my $PLUGIN = "$FindBin::Bin/../../TrueNASPlugin.pm";
unless (eval { require $PLUGIN; 1 }) {
    plan skip_all => "cannot load TrueNASPlugin.pm: $@";
}
my $PKG = 'PVE::Storage::Custom::TrueNASPlugin';
plan skip_all => "multipath activation helpers not loaded"
    unless $PKG->can('_use_multipath')
        && $PKG->can('_iscsi_reachable_portals')
        && $PKG->can('_ensure_multipath_map')
        && $PKG->can('_iscsi_requires_map');

sub _call { my ($name, @a) = @_; no strict 'refs'; return &{"${PKG}::$name"}(@a); }

no strict 'refs';
no warnings qw(redefine once);

my @LOG;
*{"${PKG}::_log"} = sub { my (undef, $l, $s, $m) = @_; push @LOG, { l => $l, s => $s, m => $m }; };
*{"${PKG}::usleep"} = sub ($) { $main::NOW += $_[0] / 1_000_000 };

# ---- _use_multipath ----

is(_call('_use_multipath', {}), 1, "tn_use_multipath missing -> on (its declared default)");
is(_call('_use_multipath', { tn_use_multipath => 1 }), 1, "tn_use_multipath 1 -> on");
is(_call('_use_multipath', { tn_use_multipath => 0 }), 0, "tn_use_multipath 0 -> off");

# ---- when activation must produce a multipath map ----

my $one = { tn_discovery_portal => '10.0.0.1:3260' };
my $two = { tn_discovery_portal => '10.0.0.1:3260', tn_portals => '10.0.1.1:3260' };
is(_call('_iscsi_portal_count', $one), 1, "one portal counted");
is(_call('_iscsi_portal_count', $two), 2, "two portals counted");
is(_call('_iscsi_portal_count', { %$two, tn_portals => '10.0.0.1, 10.0.1.1:3260' }), 2,
   "the discovery portal repeated in tn_portals (default port) is not counted twice");
ok(!_call('_iscsi_requires_map', $one), "single portal: map not required (no second path to protect)");
ok( _call('_iscsi_requires_map', $two), "two portals, tn_use_multipath unset: map required");
ok(!_call('_iscsi_requires_map', { %$two, tn_use_multipath => 0 }), "two portals, tn_use_multipath 0: not required");
ok(!_call('_iscsi_requires_map', { %$two, tn_use_by_path => 1 }), "two portals, tn_use_by_path 1: not required");

# ---- _iscsi_reachable_portals ----

my %DOWN;
my @PROBED;
*{"${PKG}::_probe_portal"} = sub {
    my ($p) = @_;
    push @PROBED, $p;
    die "iSCSI portal $p is not reachable (TCP connect failed: Connection timed out)\n" if $DOWN{$p};
    return 1;
};

my $A = '10.0.0.1:3260';
my $B = '10.0.1.1:3260';

subtest 'all portals reachable' => sub {
    (%DOWN, @PROBED, @LOG) = ();
    is_deeply([_call('_iscsi_reachable_portals', {}, $A, $B)], [$A, $B], "both returned");
    ok(!grep({ $_->{m} =~ /continuing with/ } @LOG), "no reduced-redundancy warning");
};

subtest 'one portal down: continue with the other, warn once (#174)' => sub {
    (%DOWN, @PROBED, @LOG) = ();
    $DOWN{$B} = 1;
    $main::NOW += 1000;
    my @up = eval { _call('_iscsi_reachable_portals', {}, $A, $B) };
    is($@, '', "does not die");
    is_deeply(\@up, [$A], "only the reachable portal returned");
    my @w = grep { $_->{m} =~ /continuing with 1 of 2 portal\(s\).*10\.0\.1\.1:3260/ } @LOG;
    is(scalar(@w), 1, "one warning naming the down portal");
    is($w[0]{l}, 0, "warning is visible at the default log level");

    # Inside the backoff: the down portal is not probed again, and the
    # repeat is logged at debug level only.
    (@PROBED, @LOG) = ();
    $main::NOW += 10;
    @up = _call('_iscsi_reachable_portals', {}, $A, $B);
    is_deeply(\@up, [$A], "still only the reachable portal");
    ok(!grep({ $_ eq $B } @PROBED), "down portal not probed again within the backoff");
    ok(!grep({ $_->{l} == 0 } @LOG), "no repeat of the visible warning within the log interval");

    # After the backoff the portal is probed again; once it answers it is used.
    (@PROBED, @LOG) = ();
    delete $DOWN{$B};
    $main::NOW += 61;
    @up = _call('_iscsi_reachable_portals', {}, $A, $B);
    ok(grep({ $_ eq $B } @PROBED), "down portal probed again after the backoff");
    is_deeply(\@up, [$A, $B], "recovered portal used again");
};

subtest 'every portal down: die with each reason' => sub {
    (%DOWN, @PROBED, @LOG) = ();
    $main::NOW += 1000;
    $DOWN{$A} = $DOWN{$B} = 1;
    eval { _call('_iscsi_reachable_portals', {}, $A, $B) };
    like($@, qr/10\.0\.0\.1:3260 is not reachable.*10\.0\.1\.1:3260 is not reachable/s,
         "error names both portals");
};

# ---- _ensure_multipath_map ----

my $SYSBLK = tempdir(CLEANUP => 1);
${"${PKG}::SYS_BLOCK_ROOT"} = $SYSBLK;
my $wwid = '36589cfc000000d4a541e9de89dd8f53f';
make_path("$SYSBLK/sdq/device");
{ open(my $f, '>', "$SYSBLK/sdq/device/wwid") or die; print $f "naa.6589cfc000000d4a541e9de89dd8f53f\n"; close $f; }

*{"${PKG}::abs_path"} = sub { return '/dev/sdq' };
my $MAP;           # what _dm_map_for_leaf reports
my $MAP_ON_CREATE; # set the map when `multipath <wwid>` runs
my @RUN;
*{"${PKG}::run_command"} = sub {
    my ($cmd) = @_;
    push @RUN, [@$cmd];
    $MAP = '/dev/mapper/mpatha' if $MAP_ON_CREATE && $cmd->[0] eq 'multipath' && @$cmd == 2 && $cmd->[1] eq $wwid;
    return 0;
};
*{"PVE::Tools::run_command"} = *{"${PKG}::run_command"}{CODE};
*{"${PKG}::_dm_map_for_leaf"} = sub { return $MAP };
my $HAVE_MP = 1;
*{"${PKG}::_have_multipath_cmd"} = sub { return $HAVE_MP };
my $BY = '/dev/disk/by-path/ip-10.0.0.1:3260-iscsi-iqn.x:t-lun-7';

subtest 'map already there: returned as is' => sub {
    ($MAP, $MAP_ON_CREATE, @RUN) = ('/dev/mapper/mpatha', 0);
    is(_call('_ensure_multipath_map', {}, $BY), '/dev/mapper/mpatha', "existing map returned");
    ok(!grep({ $_->[0] eq 'multipath' } @RUN), "no multipath commands needed");
};

subtest 'no map: register the WWID and wait for it (#175)' => sub {
    ($MAP, $MAP_ON_CREATE, @RUN) = (undef, 1);
    is(_call('_ensure_multipath_map', {}, $BY), '/dev/mapper/mpatha', "map built and returned");
    ok(grep({ $_->[0] eq 'multipath' && $_->[1] eq '-a' && $_->[2] eq $wwid } @RUN), "WWID registered with multipath -a");
    ok(grep({ $_->[0] eq 'multipath' && @$_ == 2 && $_->[1] eq $wwid } @RUN), "map requested for the WWID");
};

subtest 'no map ever: activation fails, no lone path (#175)' => sub {
    ($MAP, $MAP_ON_CREATE, @RUN) = (undef, 0);
    my $t0 = $main::NOW;
    my $dev = eval { _call('_ensure_multipath_map', {}, $BY) };
    ok(!defined $dev, "no device returned");
    like($@, qr/no multipath map formed for WWID $wwid.*tn_use_multipath 0/s,
         "error names the WWID and the single-path setting");
    ok($main::NOW - $t0 >= 15 && $main::NOW - $t0 < 20, "gave up after the bounded wait");
};

subtest 'multipath command missing: say so' => sub {
    ($MAP, $MAP_ON_CREATE, @RUN, $HAVE_MP) = (undef, 1, (), 0);
    eval { _call('_ensure_multipath_map', {}, $BY) };
    like($@, qr/multipath command is not installed.*multipath-tools.*tn_use_multipath 0/s,
         "error names the missing package and the single-path setting");
    ok(!grep({ $_->[0] eq 'multipath' } @RUN), "no multipath command attempted");
    $HAVE_MP = 1;
};

done_testing();
