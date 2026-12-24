#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: CLIO::Bus::Adapter::Script - a plugin-supplied adapter for a peer
# whose protocol is not the built-in HTTP inbox.

use strict;
use warnings;
use utf8;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');

use Test::More;
use CLIO::Bus::Peer;
use CLIO::Bus::Adapter;
use CLIO::Bus::Adapter::Script;
use CLIO::Bus::Wire qw(new_message);

my $dir = tempdir(CLEANUP => 1);

sub write_script {
    my ($name, $body) = @_;
    my $path = "$dir/$name";
    open my $fh, '>', $path or die $!;
    print $fh $body;
    close $fh;
    chmod 0755, $path;
    return $path;
}

my $good = write_script('acme-adapter.pl', <<'PERL');
#!/usr/bin/env perl
use strict; use warnings;
use JSON::PP;
local $/; my $in = <STDIN>;
my $req = JSON::PP->new->decode($in);
my $op = $req->{operation};
my %out;
if ($op eq 'send') {
    $out{ok} = $req->{message}{text} eq 'hello' ? 1 : 0;
    $out{error} = $out{ok} ? '' : 'bad text';
    $out{echo_from} = $req->{peer}{id};
} elsif ($op eq 'probe') {
    $out{reachable} = 1;
    $out{enabled} = 1;
    $out{instance} = 'acme-instance';
    $out{peers} = [ $req->{our_id} ];
    $out{ours} = 1;
} elsif ($op eq 'setup') {
    $out{text} = "ACME peer = $req->{identity} at $req->{listen}";
    $out{notes} = [ 'restart acme' ];
}
print JSON::PP->new->encode(\%out);
PERL

my $bad = write_script('bad-adapter.pl', <<'PERL');
#!/usr/bin/env perl
print "this is not json\n";
PERL

my $peer = CLIO::Bus::Peer->new(
    id        => 'acme-peer',
    url       => 'acme://local',
    adapter   => 'acme',
    token_env => 'ACME_TOKEN',
);

my $adapter = CLIO::Bus::Adapter::Script->new(
    peer => $peer,
    spec => { name => 'acme', script => $good },
);

# --- send -----------------------------------------------------------------

{
    my $r = $adapter->send(new_message(from => 'clio-test', to => 'acme-peer', text => 'hello'));
    ok($r->{ok}, 'script adapter send succeeds')
        or diag("error: " . ($r->{error} // '?'));

    my $r2 = $adapter->send(new_message(from => 'clio-test', to => 'acme-peer', text => 'other'));
    ok(!$r2->{ok}, 'script adapter reports a refusal from the script');
    is($r2->{error}, 'bad text', 'the script error is passed through');
}

# --- probe ----------------------------------------------------------------

{
    my $p = $adapter->probe(our_id => 'clio-test');
    ok($p->{reachable}, 'probe reachable');
    is($p->{enabled}, 1, 'probe enabled');
    is($p->{instance}, 'acme-instance', 'probe instance');
    is($p->{ours}, 1, 'probe ours');
    is(scalar(@{ $p->{peers} }), 1, 'probe peers list');
}

# --- setup ----------------------------------------------------------------

{
    my $s = $adapter->setup(identity => 'clio-abcd', listen => '127.0.0.1:8199', token_env => 'CLIO_BUS_TOKEN');
    like($s->{text}, qr/ACME peer = clio-abcd at 127\.0\.0\.1:8199/, 'setup text from the script');
    is($s->{notes}[0], 'restart acme', 'setup notes from the script');
}

# --- a broken script fails cleanly ----------------------------------------

{
    my $broken = CLIO::Bus::Adapter::Script->new(
        peer => $peer, spec => { name => 'acme', script => $bad },
    );
    my $r = $broken->send(new_message(from => 'clio-test', to => 'acme-peer', text => 'hello'));
    ok(!$r->{ok}, 'non-JSON output is a failed send');
    like($r->{error}, qr/no JSON/, 'error says the script output was not JSON');

    my $p = $broken->probe(our_id => 'clio-test');
    ok(!$p->{reachable}, 'broken probe is not reachable');
}

{
    my $missing = CLIO::Bus::Adapter::Script->new(
        peer => $peer, spec => { name => 'acme', script => "$dir/nope.pl" },
    );
    my $r = $missing->send(new_message(from => 'clio-test', to => 'acme-peer', text => 'hello'));
    ok(!$r->{ok}, 'missing script fails');
    like($r->{error}, qr/not found/, 'error says the script is missing');
}

# --- built-in adapter resolution is unchanged ------------------------------

{
    my $http_peer = CLIO::Bus::Peer->new(id => 'p', url => 'http://127.0.0.1:1');
    my $a = CLIO::Bus::Adapter->for_peer($http_peer);
    is(ref($a), 'CLIO::Bus::Adapter::HttpInbox', 'http-inbox still resolves to the built-in adapter');

    my $unknown = CLIO::Bus::Peer->new(id => 'p', url => 'http://127.0.0.1:1', adapter => 'zzz-none');
    ok(!CLIO::Bus::Adapter->for_peer($unknown), 'unknown adapter with no plugin spec is still undef');
}

done_testing();
