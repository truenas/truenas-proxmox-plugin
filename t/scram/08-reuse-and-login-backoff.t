#!/usr/bin/perl
# Broker connection reuse without a liveness probe, and login backoff (#170 follow-up).
#
# A saturated TrueNAS answered the broker's per-connection auth.me probe after
# nginx's 60 s proxy timeout had already closed the connection; each of those
# became a fresh login, which added to the load. The broker now reuses a pooled
# connection without probing it, and after a failed login stops logging in to
# that TrueNAS from the same worker for a doubling interval.
#
# Covered here without a TrueNAS: ws_open and ws_rpc are replaced with stubs.

use strict;
use warnings;
use Test::More;

# Loads subs only; main() is guarded by `unless caller`.
require "./tools/truenas-plugin-broker";

plan skip_all => "reuse/backoff helpers missing"
    unless defined &main::_is_enotauthenticated
        && defined &main::_login_failed
        && defined &main::_login_backoff_left;

no warnings qw(redefine once);
my ($opens, $rpcs, $open_dies) = (0, 0, 0);
*main::ws_open = sub {
    $opens++;
    die "TLS connect to stub failed\n" if $open_dies;
    return { sock => bless({}, 'StubSock'), next_id => 1 };
};
*main::ws_rpc = sub { $rpcs++; return { result => 1 } };
*main::linfo = sub { };
use warnings 'redefine';
{ package StubSock; sub close { 1 } sub syswrite { length $_[1] } }

subtest 'pooled connection is reused without a probe call' => sub {
    ($opens, $rpcs, $open_dies) = (0, 0, 0);
    my $scfg = { api_host => 'reuse.test', api_key => 'k1' };
    my $c1 = main::get_or_open_ws($scfg);
    my $c2 = main::get_or_open_ws($scfg);
    my $c3 = main::get_or_open_ws($scfg);
    is $opens, 1, 'one login for three uses';
    is $rpcs, 0, 'no RPC (no auth.me probe) on reuse';
    ok $c1 == $c2 && $c2 == $c3, 'same connection returned each time';
};

subtest 'failed login backs off this worker' => sub {
    ($opens, $rpcs, $open_dies) = (0, 0, 1);
    my $scfg = { api_host => 'backoff.test', api_key => 'k2' };
    eval { main::get_or_open_ws($scfg) };
    like $@, qr/TLS connect to stub failed/, 'first attempt reports the login error';
    is $opens, 1, 'one login attempted';
    eval { main::get_or_open_ws($scfg) };
    like $@, qr/backing off for \d+s/, 'second attempt is refused by the backoff';
    is $opens, 1, '...without attempting another login';

    # A different TrueNAS identity is not affected.
    $open_dies = 0;
    my $c = eval { main::get_or_open_ws({ api_host => 'other.test', api_key => 'k3' }) };
    ok $c && !$@, 'other TrueNAS identities still log in';
};

subtest 'backoff doubles and caps' => sub {
    my $sk = 'ladder.test:x';
    my $t = 1000;
    my @d = map { main::_login_failed($sk, $t) } 1 .. 6;
    is_deeply \@d, [5, 10, 20, 40, 60, 60], '5, 10, 20, 40 then capped at 60';
    ok main::_login_backoff_left($sk, $t + 59) > 0, 'still backing off just before it ends';
    is main::_login_backoff_left($sk, $t + 60), 0, 'over once the interval has passed';
    is main::_login_backoff_left('never.failed:x', $t), 0, 'no backoff for an identity that never failed';
};

subtest '_is_enotauthenticated' => sub {
    ok  main::_is_enotauthenticated({ error => { code => -32001,
            data => { error => 24, errname => 'ENOTAUTHENTICATED' } } }), 'structured errname';
    ok  main::_is_enotauthenticated({ error => { message => '[ENOTAUTHENTICATED] Not authenticated' } }),
        'errname only in the message text';
    ok !main::_is_enotauthenticated({ error => { data => { errname => 'EBUSY' } } }), 'other error';
    ok !main::_is_enotauthenticated({ result => { pw_name => 'root' } }), 'success reply';
    ok !main::_is_enotauthenticated(undef), 'no reply';
};

done_testing;
