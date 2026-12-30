#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# The compressed-tail cache key.
#
# _compressed_tail_sig keyed on message counts plus the first 40 characters
# of each message's content, and ignored tool_calls entirely. Two different
# dropped sets whose content shared a 40-character prefix - or whose
# assistant messages were tool calls with empty content - produced the same
# key, and the cached summary of the first was returned for the second.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use lib './lib';
use Test::More;
use CLIO::Core::ContextBuilder;

sub _turn {
    my ($user_text, $tool_path) = @_;
    my $msgs = [ { role => 'user', content => $user_text } ];
    if (defined $tool_path) {
        push @$msgs,
            { role => 'assistant', content => '',
              tool_calls => [ {
                  id => 'call_1', type => 'function',
                  function => { name => 'read_file', arguments => qq|{"path":"$tool_path"}| },
              } ] },
            { role => 'tool', tool_call_id => 'call_1', content => 'result' };
    }
    return $msgs;
}

# Same shape, same 40-character prefix, different request text.
my $a = [ _turn('Please audit the context pipeline and report findings about trimming') ];
my $b = [ _turn('Please audit the context pipeline and report findings about LTM scoring') ];
my $sa = CLIO::Core::ContextBuilder::_compressed_tail_sig($a, 'task', 5000);
my $sb = CLIO::Core::ContextBuilder::_compressed_tail_sig($b, 'task', 5000);
isnt($sa, $sb, 'differing content after the 40-char prefix gives a different key');

# Differ only in the tool call's arguments.
my $c = [ _turn('same request text for both of these turns', '/tmp/one.txt') ];
my $d = [ _turn('same request text for both of these turns', '/tmp/two.txt') ];
my $sc = CLIO::Core::ContextBuilder::_compressed_tail_sig($c, 'task', 5000);
my $sd = CLIO::Core::ContextBuilder::_compressed_tail_sig($d, 'task', 5000);
isnt($sc, $sd, 'differing tool call arguments gives a different key');

# Identical inputs still share a key (the cache must still hit).
my $e = [ _turn('same request text for both of these turns', '/tmp/one.txt') ];
my $se = CLIO::Core::ContextBuilder::_compressed_tail_sig($e, 'task', 5000);
is($sc, $se, 'identical inputs give the same key');

# A different cap is a different summary.
my $sf = CLIO::Core::ContextBuilder::_compressed_tail_sig($e, 'task', 6000);
isnt($sc, $sf, 'a different cap gives a different key');

# A different active task is a different summary.
my $sg = CLIO::Core::ContextBuilder::_compressed_tail_sig($e, 'other task', 5000);
isnt($sc, $sg, 'a different active task gives a different key');

done_testing();