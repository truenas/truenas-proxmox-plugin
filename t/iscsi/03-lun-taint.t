#!/usr/bin/perl -T
# A LUN number read from the TrueNAS API must not leave a tainted device path (#176).
#
# pvedaemon runs Perl with -T. A cloud-init volume carries no LUN in its name, so
# path() asks TrueNAS for it; when the device is not attached yet, path() builds a
# /dev/disk/by-path string from that number. The number came from the API reply,
# so the string was tainted and PVE's `qemu-img dd` of the cloud-init ISO died
# with "Insecure dependency in exec".
#
# This file runs under -T and feeds a tainted LUN through stubbed TrueNAS calls.
#
# Run with:  prove -v -I t/iscsi/lib t/iscsi/03-lun-taint.t

use strict;
use warnings;
use Test::More;
use Scalar::Util qw(tainted);

$ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

my ($here) = (__FILE__ =~ m{^(.*)/[^/]+$});
$here = '.' unless defined $here;
($here) = ($here =~ m{^([\w./-]+)$});
# Taint mode leaves '.' out of @INC: make a relative path explicit.
$here = "./$here" unless $here =~ m{^\.?/};
my $PLUGIN = "$here/../../TrueNASPlugin.pm";
unless (eval { require $PLUGIN; 1 }) {
    plan skip_all => "cannot load TrueNASPlugin.pm: $@";
}
my $PKG = 'PVE::Storage::Custom::TrueNASPlugin';

# A tainted value: anything concatenated with data from the environment is.
my $TAINT = substr($ENV{HOME} // $0, 0, 0);
my $tainted_lun = "7$TAINT";
plan skip_all => "perl is not running with taint checks" unless tainted($tainted_lun);

sub _call { my ($name, @a) = @_; no strict 'refs'; return &{"${PKG}::$name"}(@a); }

no strict 'refs';
no warnings qw(redefine once);

my $LUNID;
*{"${PKG}::_tn_extent_query_by_disk"} = sub { return [ { id => 41 } ] };
*{"${PKG}::_resolve_target_id"} = sub { return 1 };
*{"${PKG}::_tn_targetextent_query_by_target_extent"} = sub { return [ { lunid => $LUNID } ] };
*{"${PKG}::_log"} = sub { };

my $scfg = {
    tn_transport_mode   => 'iscsi',
    tn_dataset          => 'tank/proxmox',
    tn_discovery_portal => '192.168.1.249:3260',
    tn_target_iqn       => 'iqn.2011-08.org.truenas.ctl:proxmox-tn2510',
};

subtest '_current_lun_for_zname' => sub {
    $LUNID = $tainted_lun;
    my $lun = _call('_current_lun_for_zname', $scfg, 'vm-9997-cloudinit');
    is($lun, '7', "returns the LUN number");
    ok(!tainted($lun), "the returned LUN is not tainted");

    $LUNID = "7; rm -rf /$TAINT";
    ok(!defined _call('_current_lun_for_zname', $scfg, 'vm-9997-cloudinit'),
       "a non-numeric lunid is rejected");
    $LUNID = undef;
    ok(!defined _call('_current_lun_for_zname', $scfg, 'vm-9997-cloudinit'),
       "a missing lunid gives undef");
};

subtest 'path() fallback for an unattached cloud-init volume' => sub {
    # Device not attached: the lookup fails and path() builds the by-path string.
    *{"${PKG}::_iscsi_login_all"} = sub { };
    *{"${PKG}::_device_for_lun"}  = sub { die "device not attached\n" };

    $LUNID = $tainted_lun;
    my ($dev) = $PKG->path($scfg, 'vm-9997-cloudinit', 'truenas-2510');
    is($dev, '/dev/disk/by-path/ip-192.168.1.249:3260-iscsi-iqn.2011-08.org.truenas.ctl:proxmox-tn2510-lun-7',
       "deterministic by-path returned");
    ok(!tainted($dev), "the by-path string is not tainted");

    # The guard in path() holds on its own, whatever the LUN source.
    local *{"${PKG}::_resolve_iscsi_lun"} = sub { return $tainted_lun };
    ($dev) = $PKG->path($scfg, 'vm-9997-cloudinit', 'truenas-2510');
    ok(!tainted($dev), "still untainted when the resolver hands back a tainted LUN");

    # t/iscsi/lib stubs PVE::Tools::run_command; system() gets the same taint check.
    my $ok = eval { system('/bin/true', "of=$dev") == 0 };
    ok($ok, "a command can be run with the path under -T") or diag($@);
};

done_testing();
