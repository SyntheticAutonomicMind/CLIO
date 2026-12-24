#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: a plugin can contribute a bus profile, and CLIO::Bus::Profile sees it.

use strict;
use warnings;
use utf8;
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');

use Test::More;
use CLIO::Util::JSON qw(encode_json);

my $home = tempdir(CLEANUP => 1);
local $ENV{HOME} = $home;

# --- a plugin with a bus_profiles entry -----------------------------------

my $plugin_dir = "$home/.clio/plugins/demo-peer";
make_path($plugin_dir);

open my $fh, '>:encoding(UTF-8)', "$plugin_dir/plugin.json" or die $!;
print $fh encode_json({
    name        => 'demo-peer',
    version     => '1.0.0',
    description => 'Demo bus peer adapter',
    bus_profiles => [
        {
            name           => 'demopeer',
            adapter        => 'http-inbox',
            token_env      => 'DEMOPEER_BUS_TOKEN',
            default_url    => 'http://127.0.0.1:9200',
            setup_template => "DEMOPEER:\n  peer = {{identity}}\n  url = http://{{listen}}\n  token = {{token_env}}\n",
            setup_note     => 'restart demopeer',
        },
    ],
    bus_adapters => [
        { name => 'demo-adapter', script => 'bin/adapter.pl', operations => ['send', 'probe'] },
    ],
});
close $fh;

# --- PluginManager loads it ------------------------------------------------

use CLIO::Core::PluginManager;
my $pm = CLIO::Core::PluginManager->new();
$pm->load_plugins();

my $profiles = $pm->bus_profiles;
ok(ref($profiles) eq 'HASH' && $profiles->{demopeer}, 'PluginManager exposes the plugin bus profile');
is($profiles->{demopeer}{token_env}, 'DEMOPEER_BUS_TOKEN', 'profile token_env');
is($profiles->{demopeer}{adapter}, 'http-inbox', 'profile adapter');

my $adapters = $pm->bus_adapters;
ok(ref($adapters) eq 'HASH' && $adapters->{'demo-adapter'}, 'PluginManager exposes the plugin bus adapter');
like($adapters->{'demo-adapter'}{script}, qr{demo-peer/bin/adapter\.pl$}, 'adapter script resolved under the plugin dir');

# --- the adapter resolves for a peer that names it -------------------------

require CLIO::Bus::Adapter;
require CLIO::Bus::Peer;
my $bus_adapter = CLIO::Bus::Adapter->for_peer(
    CLIO::Bus::Peer->new(id => 'x', url => 'acme://local', adapter => 'demo-adapter')
);
ok($bus_adapter, 'a peer naming a plugin adapter resolves');
is(ref($bus_adapter), 'CLIO::Bus::Adapter::Script', 'it is the script adapter');

# --- CLIO::Bus::Profile sees it --------------------------------------------

use CLIO::Bus::Profile;

my $profile = CLIO::Bus::Profile->get('demopeer');
ok($profile, 'the profile is resolvable by name');
is($profile->{token_env}, 'DEMOPEER_BUS_TOKEN', 'resolved profile token_env');
is($profile->{default_url}, 'http://127.0.0.1:9200', 'resolved profile default_url');

my $setup = $profile->setup_text(identity => 'clio-abcd', listen => '127.0.0.1:8199', token_env => 'CLIO_BUS_TOKEN');
like($setup->{text}, qr/peer = clio-abcd/, 'profile setup template substitutes identity');
like($setup->{text}, qr/url = http:\/\/127\.0\.0\.1:8199/, 'profile setup template substitutes listen');
is($setup->{notes}[0], 'restart demopeer', 'profile setup note carried');

# --- the built-in profile is still there -----------------------------------

ok(CLIO::Bus::Profile->get('http-inbox'), 'built-in profile still available');

done_testing();
