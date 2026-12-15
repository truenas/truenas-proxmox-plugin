#!/usr/bin/perl
# Idle keepalive (#170): a pooled broker connection must survive TrueNAS's
# 60 s idle close.
#
# TrueNAS closes an API WebSocket that carries no client traffic for 60 s.
# Before the broker sent keepalive pings, a connection that sat idle past
# that limit was dead by the next call: the liveness probe failed and the
# worker logged in again. On a quiet node that was nearly every call.
#
# Sequence:
#   1. Drive a burst of calls through the broker so its workers hold open,
#      authenticated connections to the TrueNAS under test.
#   2. Stay idle for IDLE_SECS (default 90, comfortably past the 60 s close).
#   3. Drive a second burst.
#   4. Read this node's broker journal for the window from the start of the
#      idle period: there must be no "liveness probe failed" reopen for this
#      TrueNAS, and no failed keepalive ping.
#
# The check reads the local broker journal rather than the TrueNAS audit
# log on purpose: the audit log counts logins from every node in a cluster,
# the journal counts only this broker's.
#
# Pre-fix: fails at step 4 (one reopen per worker that served the second
# burst). Post-fix: passes.

use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use Test::More;
use RateLimit::Harness qw(env_require env_get test_scfg say_diag);

my $is_root  = ($> == 0);
my $has_jctl = (system("which journalctl >/dev/null 2>&1") == 0);
plan skip_all => "15-idle-keepalive needs root + journalctl"
    unless $is_root && $has_jctl;

plan tests => 4;

my $idle  = env_get('IDLE_SECS', 90);
my $burst = env_get('KEEPALIVE_BURST', 12);

my $scfg = test_scfg();
my $host = $scfg->{api_host};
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

sub journal_since {
    my ($epoch) = @_;
    my $out = `journalctl -u truenas-plugin-broker --since \@$epoch --no-pager -o cat 2>/dev/null`;
    return [ split /\n/, ($out // '') ];
}

# 1. Prime.
is(burst_ok($burst), $burst, "priming burst: $burst of $burst calls succeeded");

# 2. Idle. Start the window one second late so the priming burst's own
# log lines (which may include first-time opens) fall outside it.
sleep 1;
my $t0 = time();
say_diag("idle for ${idle}s (TrueNAS closes an idle WebSocket at 60 s)");
sleep $idle;

# 3. Second burst.
is(burst_ok($burst), $burst, "post-idle burst: $burst of $burst calls succeeded");

# 4. Journal.
sleep 1;
my $lines = journal_since($t0);
my @reopen = grep { /liveness probe failed for \Q$host\E:/ } @$lines;
is(scalar(@reopen), 0,
    "no liveness-probe reopen for $host after ${idle}s idle")
    or diag(join("\n", @reopen));

my @pingfail = grep { /keepalive ping failed for \Q$host\E:/ } @$lines;
is(scalar(@pingfail), 0, "no failed keepalive ping for $host")
    or diag(join("\n", @pingfail));

done_testing();
