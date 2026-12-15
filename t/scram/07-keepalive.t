#!/usr/bin/perl
# Unit test for the #170 fix: TrueNAS closes a WebSocket that carries no
# client traffic for 60 s, and the broker used to send nothing on an idle
# pooled connection. On a quiet node the next call then found a dead socket,
# the liveness probe failed and the worker paid a full re-login (per worker,
# per node). The broker now sends a WebSocket ping on every pooled
# connection that has been quiet for a while.

use strict;
use warnings;
use Test::More;

# Loads subs only; main() is guarded by `unless caller`.
require "./tools/truenas-plugin-broker";

plan skip_all => "_keepalive_due helper missing"
    unless defined &main::_keepalive_due;

# Minimal stand-in for the upstream socket: records what is written and
# serves canned bytes to reads.
{
    package FakeSock;
    sub new {
        my ($class, %a) = @_;
        return bless { out => '', in => ($a{in} // ''), fail => $a{fail} }, $class;
    }
    sub syswrite {
        my ($self, $data) = @_;
        return undef if $self->{fail};
        $self->{out} .= $data;
        return length $data;
    }
    sub sysread {
        my ($self, undef, $len) = @_;
        my $chunk = substr($self->{in}, 0, $len, '');
        $_[1] = $chunk;
        return length $chunk;
    }
}

my $now  = 1_000_000;
my $sock = FakeSock->new;
sub entry { my (%a) = @_; return { conn => { sock => $sock }, %a }; }

# ----- the ping frame ----------------------------------------------------

subtest 'ws_send_ping writes a masked, empty ping frame' => sub {
    my $s = FakeSock->new;
    ok main::ws_send_ping($s), 'returns true when the write succeeds';
    is length($s->{out}), 6, '2 header bytes + 4 mask bytes, no payload';
    is unpack('C', substr($s->{out}, 0, 1)), 0x89, 'FIN + opcode 0x9 (ping)';
    is unpack('C', substr($s->{out}, 1, 1)), 0x80,
       'mask bit set, payload length 0 (client frames must be masked)';
};

subtest 'ws_send_ping reports a failed write' => sub {
    ok !main::ws_send_ping(FakeSock->new(fail => 1)), 'returns false when syswrite fails';
};

subtest 'a pong reply is skipped when the next RPC reply is read' => sub {
    my $payload = '{"jsonrpc":"2.0","id":1,"result":true}';
    my $in = "\x8A\x00" . "\x81" . pack('C', length $payload) . $payload;
    is main::ws_recv_text(FakeSock->new(in => $in)), $payload,
       'text reply is returned; the pong in front of it is ignored';
};

# ----- when a ping is due ------------------------------------------------

subtest 'a quiet entry is due before the 60 s server timeout' => sub {
    ok main::_keepalive_due(entry(last_used => $now - 59), $now),
       'quiet for 59 s -> due';
    ok main::_keepalive_due(entry(last_used => $now - 3600), $now),
       'quiet for an hour -> due';
};

subtest 'a recently used entry is not pinged' => sub {
    ok !main::_keepalive_due(entry(last_used => $now), $now),     'RPC just now -> not due';
    ok !main::_keepalive_due(entry(last_used => $now - 1), $now), '1 s quiet -> not due';
};

subtest 'a ping restarts the idle clock' => sub {
    ok !main::_keepalive_due(entry(last_used => $now - 300, last_keepalive => $now), $now),
       'pinged just now -> not due again';
    ok main::_keepalive_due(entry(last_used => $now - 300, last_keepalive => $now - 59), $now),
       'last ping 59 s ago -> due again';
};

subtest 'an RPC after the last ping restarts the idle clock too' => sub {
    ok !main::_keepalive_due(entry(last_used => $now, last_keepalive => $now - 300), $now),
       'RPC newer than the last ping -> not due';
};

subtest 'the interval beats the server timeout and is not zero' => sub {
    my ($interval) = grep { main::_keepalive_due(entry(last_used => $now - $_), $now) } 0 .. 120;
    ok defined $interval, 'an entry becomes due within 2 minutes';
    ok $interval >= 1 && $interval < 60,
       "keepalive interval (" . ($interval // 'undef') . " s) is above 0 and below TrueNAS's 60 s idle timeout";
};

subtest 'entries without a usable connection are never due' => sub {
    ok !main::_keepalive_due(undef, $now),                                   'undef entry';
    ok !main::_keepalive_due("junk", $now),                                  'non-hash entry';
    ok !main::_keepalive_due({ last_used => $now - 3600 }, $now),            'no conn';
    ok !main::_keepalive_due({ conn => {}, last_used => $now - 3600 }, $now), 'conn without a socket';
};

subtest '_keepalive_due does not modify the entry' => sub {
    my $e = entry(last_used => $now - 300, last_keepalive => $now - 100);
    main::_keepalive_due($e, $now);
    is $e->{last_used},      $now - 300, 'last_used untouched (reap_idle still sees real use)';
    is $e->{last_keepalive}, $now - 100, 'last_keepalive untouched';
};

done_testing();
