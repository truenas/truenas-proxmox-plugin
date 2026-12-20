#!/usr/bin/perl
# Idle keepalive (#170): a pooled broker connection must survive TrueNAS's
# 60 s idle close.
#
# TrueNAS closes an API WebSocket that carries no client traffic for 60 s.
# Before the broker sent keepalive pings, a connection that sat idle past
# that limit was dead by the next call, and the worker logged in again. On a
# quiet node that was nearly every call.
#
# Sequence:
#   1. Drive a burst of calls through the broker so its workers hold open,
#      authenticated connections to the TrueNAS under test.
#   2. Stay idle for IDLE_SECS (default 90, comfortably past the 60 s close).
#   3. Drive a second burst.
#   4. Read this node's broker journal: no worker that was already logged in
#      to this TrueNAS before the idle period may log in to it again after
#      it, no call may lose its reply, and no keepalive ping may fail.
#
# Step 4 counts re-logins rather than log lines of any one mechanism, so it
# holds whether the broker detects a dead connection with a liveness probe
# (2.1.25~beta14 and earlier) or on the call itself (later releases). A
# worker the priming burst did not reach logs in for the first time during
# step 3; that is reported as a note, not a failure.
#
# The check reads the local broker journal rather than the TrueNAS audit
# log on purpose: the audit log counts logins from every node in a cluster,
# the journal counts only this broker's.
#
# Before the keepalive: fails at step 4 (one re-login per worker that served
# the second burst). With it: passes.

use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use Test::More;
use Digest::SHA qw(sha1_hex);
use RateLimit::Harness qw(env_require env_get test_scfg say_diag);

my $is_root  = ($> == 0);
my $has_jctl = (system("which journalctl >/dev/null 2>&1") == 0);
plan skip_all => "15-idle-keepalive needs root + journalctl"
    unless $is_root && $has_jctl;

plan tests => 5;

my $idle  = env_get('IDLE_SECS', 90);
my $burst = env_get('KEEPALIVE_BURST', 24);

my $scfg = test_scfg();
my $host = $scfg->{api_host};

# The broker keys its pool by TrueNAS host plus a hash of the identity it
# logs in with (see scfg_key in tools/truenas-plugin-broker). Other storages
# on this node can reach the same TrueNAS under a different identity, and
# pvestatd keeps those busy in the background, so every journal check below
# is narrowed to this test's own identity.
my $sk = $host . ':' . sha1_hex(join '|',
    ($scfg->{tn_api_key} // ''), ($scfg->{tn_api_username} // ''),
    ($scfg->{tn_auth_mechanism} || 'auto'));
require PVE::Storage::Custom::TrueNASPlugin;

sub burst_ok {
    my ($n) = @_;
    my $ok = 0;
    for (1 .. $n) {
        my $r = eval {
            PVE::Storage::Custom::TrueNASPlugin::_api_call($scfg, 'system.version', []);
        };
        $ok++ if !$@ && defined $r;
    }
    return $ok;
}

# Broker journal since the current broker instance started, as
# [ epoch, pid, message ] triples.
sub broker_journal {
    my $since = `systemctl show truenas-plugin-broker -p ActiveEnterTimestamp --value 2>/dev/null`;
    chomp $since;
    $since = '-1h' if $since eq '' || $since eq 'n/a';
    my $out = `journalctl -u truenas-plugin-broker --since '$since' --no-pager -o short-unix 2>/dev/null`;
    my @rows;
    for my $line (split /\n/, ($out // '')) {
        next unless $line =~ /^(\d+(?:\.\d+)?)\s+\S+\s+[^\[]+\[(\d+)\]:\s+(.*)$/;
        push @rows, [ $1, $2, $3 ];
    }
    return \@rows;
}

# 1. Prime.
is(burst_ok($burst), $burst, "priming burst: $burst of $burst calls succeeded");

# 2. Idle. Start the window one second late so the priming burst's own
# log lines fall before it.
sleep 1;
my $t0 = time();
say_diag("idle for ${idle}s (TrueNAS closes an idle WebSocket at 60 s)");
sleep $idle;

# 3. Second burst.
is(burst_ok($burst), $burst, "post-idle burst: $burst of $burst calls succeeded");

# 4. Journal.
sleep 1;
my $rows = broker_journal();
my $opened_re = qr/opened WS for \Q$sk\E\b/;
my %logged_in_before = map { $_->[1] => 1 } grep { $_->[0] < $t0 && $_->[2] =~ $opened_re } @$rows;
my @after = grep { $_->[0] >= $t0 } @$rows;

my @relogin = grep { $_->[2] =~ $opened_re && $logged_in_before{ $_->[1] } } @after;
my @first   = grep { $_->[2] =~ $opened_re && !$logged_in_before{ $_->[1] } } @after;
diag(scalar(@first) . " worker(s) not reached by the priming burst logged in for the first time after the idle period")
    if @first;

is(scalar(@relogin), 0, "no worker re-logged in to $host after ${idle}s idle")
    or diag(join("\n", map { "pid $_->[1]: $_->[2]" } @relogin));

my @lost = grep { $_->[2] =~ /(no response from upstream|liveness probe failed for) .*\Q$sk\E\b/ } @after;
is(scalar(@lost), 0, "no lost reply or failed liveness probe for $host")
    or diag(join("\n", map { $_->[2] } @lost));

my @pingfail = grep { $_->[2] =~ /keepalive ping failed for \Q$sk\E\b/ } @after;
is(scalar(@pingfail), 0, "no failed keepalive ping for $host")
    or diag(join("\n", map { $_->[2] } @pingfail));

done_testing();
