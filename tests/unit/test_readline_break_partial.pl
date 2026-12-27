#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: an event that breaks the prompt keeps what the user had typed.
#
# ReadLine's event callback returns 'BREAK' when an agent or peer message
# needs the model now. If the user had text in the buffer the old code
# redrew the line and kept waiting - the message stayed unseen until Enter -
# and the control hash it did return carried an empty partial_input. The
# buffer is now returned with the signal so Chat can restore it.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Spec;

BEGIN {
    no warnings 'redefine';
    eval { require CLIO::Compat::Terminal; };
    *CLIO::Compat::Terminal::ReadMode   = sub { };
    *CLIO::Compat::Terminal::ReadKey    = sub { return undef };
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return (80, 24) };
    *CLIO::Compat::Terminal::terminal_control_available = sub { return 0 };
}

use CLIO::Core::ReadLine;

my $rl = CLIO::Core::ReadLine->new(prompt => '> ', debug => 0);

sub run_break {
    my ($prefill, $cb) = @_;

    my $out = '';
    open my $sink, '>', \$out;
    open my $devnull, '<', File::Spec->devnull or die "devnull: $!";

    my $result;
    {
        local *STDOUT = $sink;
        local *STDIN  = $devnull;
        $result = $rl->readline('> ', event_callback => $cb, prefill => $prefill);
    }

    close $sink;
    close $devnull;
    return $result;
}

{
    my $calls = 0;
    my $r = run_break('half typed answer', sub { $calls++; return 'BREAK' });
    ok(ref($r) eq 'HASH', 'BREAK returns a control hash');
    is($r->{type} // '', '__AGENT_EVENT__', 'it is the agent event signal');
    is($r->{partial_input} // '', 'half typed answer',
        'the text typed before the break is preserved');
    cmp_ok($calls, '>=', 1, 'the callback ran');
}

{
    my $r = run_break('', sub { return 'BREAK' });
    is($r->{type} // '', '__AGENT_EVENT__', 'an empty buffer still signals the event');
    is($r->{partial_input} // '', '', 'an empty buffer stays empty');
}

done_testing();
