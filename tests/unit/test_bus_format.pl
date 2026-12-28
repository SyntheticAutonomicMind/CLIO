#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: one wording for every bus event.
#
# A bus event is shown with the label MESSAGE BUS and a headline, and the
# same headline is what the model receives. This test pins the label, the
# inbound block shape, the headline builders for the bus_* operations, the
# registry's display_name_for, and the transcript line Chat prints.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');

BEGIN {
    no warnings 'redefine';
    eval { require CLIO::Compat::Terminal; };
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return (80, 24); };
    *CLIO::Compat::Terminal::ReadMode     = sub { };
    *CLIO::Compat::Terminal::ReadKey      = sub { undef };
}
BEGIN { $ENV{CLIO_NO_CONFIG_LOAD} = 1; }

use Test::More;
use CLIO::Bus::Format;
use CLIO::UI::Chat;
use CLIO::Tools::Registry;
use CLIO::Tools::BusOperations;
use CLIO::Tools::FileOperations;

$ENV{HOME} = tempdir(CLEANUP => 1);

# ---------------------------------------------------------------------------
# The label
# ---------------------------------------------------------------------------

is(CLIO::Bus::Format::label(), 'MESSAGE BUS', 'every bus event carries the MESSAGE BUS label');

# ---------------------------------------------------------------------------
# An arriving peer message
# ---------------------------------------------------------------------------

is(CLIO::Bus::Format::inbound_headline(from => 'mandy', kind => 'question'),
    'new from mandy (question)', 'inbound headline names the sender and the kind');

is(CLIO::Bus::Format::inbound_headline(from => 'mandy'),
    'new from mandy (message)', 'a missing kind defaults to message');

is(CLIO::Bus::Format::inbound_headline(from => 'mandy', kind => 'message',
        index => 2, total => 5),
    'new from mandy (message) 2/5', 'a batch is numbered');

is(CLIO::Bus::Format::inbound_headline(from => 'mandy', kind => 'message',
        index => 1, total => 1),
    'new from mandy (message)', 'a single message is not numbered');

my $block = CLIO::Bus::Format::inbound_block(
    from => 'mandy', kind => 'question', text => "one line\ntwo lines",
    index => 1, total => 2,
);

like($block, qr/^\[MESSAGE BUS\] new from mandy \(question\) 1\/2\n/,
    'the block the model receives opens with the label and the headline');
like($block, qr/one line\ntwo lines/, 'and carries the text verbatim');
like($block, qr/Peer message \(not the user\)\. Reply with bus_send\(peer: "mandy"/,
    'and the reply hint names the peer');

# ---------------------------------------------------------------------------
# The headlines the bus_* operations are shown under
# ---------------------------------------------------------------------------

is(CLIO::Bus::Format::sent_headline('mandy', 1), 'sent to mandy (delivered)',
    'a delivered send');
is(CLIO::Bus::Format::sent_headline('mandy', 0), 'queued for mandy (pending)',
    'a send that did not land');
is(CLIO::Bus::Format::ack_headline('mandy', '4c3e951086bc498c9cab28fc316f491b'),
    'acknowledged mandy (4c3e951086bc)', 'an ack shows the short id');
is(CLIO::Bus::Format::ack_pending_headline('mandy'), 'queued an ack for mandy (pending)',
    'an ack that did not land');
is(CLIO::Bus::Format::inbox_headline(1), 'inbox: 1 message', 'inbox of one');
is(CLIO::Bus::Format::inbox_headline(3), 'inbox: 3 messages', 'inbox of three');
is(CLIO::Bus::Format::inbox_headline(0), 'inbox: empty', 'an empty inbox');
is(CLIO::Bus::Format::history_headline(2), 'history: 2 messages', 'history count');
is(CLIO::Bus::Format::peers_headline(['mandy']), 'peers: mandy', 'peer list');
is(CLIO::Bus::Format::peers_headline([]), 'peers: none', 'no peers');

like(CLIO::Bus::Format::status_headline(identity => 'clio', listen => '127.0.0.1:8199',
        peers => ['mandy'], in => 3, out => 5, pending => 1),
    qr/^identity clio, listening on 127\.0\.0\.1:8199, peers: mandy, 3 in \/ 5 out \/ 1 pending$/,
    'status headline carries identity, listen address, peers and traffic');

# ---------------------------------------------------------------------------
# The registry decides the label, so the bus_tool callables read MESSAGE BUS
# ---------------------------------------------------------------------------

my $registry = CLIO::Tools::Registry->new();
$registry->register_tool(CLIO::Tools::BusOperations->new(debug => 0));
$registry->register_tool(CLIO::Tools::FileOperations->new(debug => 0));

is($registry->display_name_for('bus_send'), 'MESSAGE BUS',
    'a bus_send is shown as MESSAGE BUS');
is($registry->display_name_for('bus_inbox'), 'MESSAGE BUS',
    'a bus_inbox is shown as MESSAGE BUS');
is($registry->display_name_for('file_search'), 'FILE SEARCH',
    'a tool without a display_name keeps the mechanical label');
is($registry->display_name_for('not_a_tool'), 'NOT A TOOL',
    'an unregistered name still gets a label');

# ---------------------------------------------------------------------------
# The transcript line Chat prints for an arriving peer message
# ---------------------------------------------------------------------------

sub _display_capture {
    my ($chat, $alerts) = @_;
    my $buf = '';
    {
        open my $fh, '>:encoding(UTF-8)', \$buf or die "capture: $!";
        local *STDOUT = $fh;
        $chat->_display_agent_event($alerts);
    }
    # The handle encoded to UTF-8 bytes; compare characters from here on.
    utf8::decode($buf);
    return $buf;
}

my $chat = eval {
    CLIO::UI::Chat->new(debug => 0, config => undef, session => undef,
        ai_agent => undef, no_color => 1)
};
ok(defined $chat && !$@, 'Chat->new succeeds') or BAIL_OUT("no chat: $@");

my $one = _display_capture($chat, [
    { message_type => 'peer_message', agent_id => 'mandy', kind => 'question',
      text => 'please answer' },
]);

like($one, qr/MESSAGE BUS.*new from mandy \(question\)/,
    'the transcript line is the label and the headline');
like($one, qr/^    please answer$/m, 'the peer text is indented under it');
unlike($one, qr/Peer message \(not the user\)/,
    'the reply hint is addressed to the model, not printed for the person');
unlike($one, qr/SYSTEM/, 'a peer message is not printed as a system message');

# The line is a tool header line, so it is drawn with the same symbol the
# tool header path asks the theme for - not with ui_char()'s placeholder for
# a name it does not know.
my $bullet = CLIO::UI::Terminal::ui_char('bullet');
my $sep    = CLIO::UI::Terminal::ui_char('separator');
my $hz     = CLIO::UI::Terminal::box_char('horizontal');

like($one, qr/^\Q$bullet\E MESSAGE BUS \Q$sep\E new from mandy \(question\)$/m,
    'the transcript line uses the tool header bullet and separator');
unlike($one, qr/\?/, 'no placeholder glyph stands in for a symbol');

# A tool result with a body is framed by the dim hrules; so is this one.
my $rule = $hz x 20;
like($one, qr/^    \Q$rule\E/m, 'the body is framed with the dim hrule');

my $two = _display_capture($chat, [
    { message_type => 'peer_message', agent_id => 'mandy', kind => 'message',
      text => 'first' },
    { message_type => 'peer_message', agent_id => 'mandy', kind => 'message',
      text => 'second' },
]);

like($two, qr/MESSAGE BUS.*new from mandy \(message\) 1\/2/, 'a batch keeps its order');
like($two, qr/MESSAGE BUS.*new from mandy \(message\) 2\/2/, 'and its count');

# A piped transcript carries no box-drawing chrome: the header and the
# indented text only.
my $piped_chat = CLIO::UI::Chat->new(debug => 0, config => undef, session => undef,
    ai_agent => undef, no_color => 1, non_interactive => 1);
my $piped = _display_capture($piped_chat, [
    { message_type => 'peer_message', agent_id => 'mandy', kind => 'message',
      text => 'piped answer' },
]);
like($piped, qr/^    piped answer$/m, 'a piped transcript keeps the indented text');
unlike($piped, qr/\Q$hz\E/, 'and leaves the hrule chrome to interactive output');

my $agent_out = _display_capture($chat, [
    { message_type => 'agent_message', agent_id => 'AGENT-1', kind => 'completion' },
]);

like($agent_out, qr/SYSTEM/, 'a sub-agent report is still a system message');
like($agent_out, qr/\[agent event\] AGENT-1 \(completion\) reported in/,
    'and points the manager at agent_inbox()');

done_testing();
