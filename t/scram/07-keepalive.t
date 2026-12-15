#!/usr/bin/perl
# Unit test for the #170 keepalive: the broker pings pooled WebSockets that
# have carried no traffic from us, so TrueNAS does not close them at its
# 60 s idle limit and force a new login on the next call.
#
# Covers the pieces that can be tested without a TrueNAS: the ping frame
# on the wire, the result of ws_send_ping for good and bad writes, and the
# "is a ping due" decision. The effect on a real connection is a lab test.

use strict;
use warnings;
use Test::More;

# Loads subs only; main() is guarded by `unless caller`.
require "./tools/truenas-plugin-broker";

plan skip_all => "keepalive helpers missing"
    unless defined &main::ws_ping_frame
        && defined &main::ws_send_ping
        && defined &main::_keepalive_due;

{
    package FakeSock;
    sub new      { my ($c, %a) = @_; return bless { %a, written => '' }, $c; }
    sub syswrite {
        my ($s, $buf) = @_;
        die "boom\n" if $s->{die};
        return undef if $s->{fail};
        my $n = defined $s->{short} ? $s->{short} : length($buf);
        $s->{written} .= substr($buf, 0, $n);
        return $n;
    }
}

subtest 'ping frame is a masked, empty, final ping' => sub {
    my $f = main::ws_ping_frame();
    is length($f), 6, 'two header bytes plus a four-byte mask key';
    my ($b1, $b2) = unpack('CC', $f);
    is $b1 & 0x80, 0x80, 'FIN set';
    is $b1 & 0x70, 0,    'no reserved bits';
    is $b1 & 0x0F, 0x09, 'opcode is ping';
    is $b2 & 0x80, 0x80, 'client frame is masked';
    is $b2 & 0x7F, 0,    'payload length is zero';
};

subtest 'ws_send_ping reports whether the frame went out' => sub {
    my $ok = FakeSock->new();
    is main::ws_send_ping($ok), 1, 'full write -> true';
    is length($ok->{written}), 6, 'six bytes written';

    is main::ws_send_ping(FakeSock->new(fail => 1)),  0, 'undef from syswrite -> false';
    is main::ws_send_ping(FakeSock->new(short => 3)), 0, 'short write -> false';
    is main::ws_send_ping(FakeSock->new(short => 0)), 0, 'zero-byte write -> false';

    my $r = eval { main::ws_send_ping(FakeSock->new(die => 1)) };
    ok !$r && $@, 'a dying socket propagates so the caller can drop the entry';
};

subtest '_keepalive_due' => sub {
    my $now = 1_000_000;
    ok !main::_keepalive_due({ last_used => $now },      $now), 'just used: not due';
    ok !main::_keepalive_due({ last_used => $now - 19 }, $now), '19 s idle: not due';
    ok  main::_keepalive_due({ last_used => $now - 20 }, $now), '20 s idle: due';
    ok  main::_keepalive_due({ last_used => $now - 500 }, $now), 'long idle, never pinged: due';

    ok !main::_keepalive_due({ last_used => $now - 500, last_ping => $now - 5 }, $now),
       'long idle but pinged 5 s ago: not due';
    ok  main::_keepalive_due({ last_used => $now - 500, last_ping => $now - 25 }, $now),
       'long idle and last ping 25 s ago: due';
    ok !main::_keepalive_due({ last_used => $now - 3, last_ping => $now - 40 }, $now),
       'a recent call counts as traffic even if the last ping is old';

    ok  main::_keepalive_due({}, $now), 'entry with no stamps: due';
};

subtest 'pool intervals use the monotonic clock' => sub {
    plan skip_all => "mono_now helper missing" unless defined &main::mono_now;
    my $a = main::mono_now();
    my $b = main::mono_now();
    ok $b >= $a, 'mono_now does not go backwards';
    # The monotonic clock counts from an arbitrary point (boot on Linux), so
    # it is nowhere near the Unix epoch. This guards against a refactor that
    # quietly points mono_now back at the wall clock.
    ok abs($a - time()) > 86400 * 365, 'mono_now is not the wall clock';
};

done_testing;
