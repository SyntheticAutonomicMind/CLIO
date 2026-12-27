#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::Chat::Security;

use strict;
use warnings;
use utf8;

use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Compat::Terminal qw(ReadKey ReadMode);
use CLIO::Security::Consent;

=head1 NAME

CLIO::UI::Chat::Security - Agent authorization and message handling extracted from Chat.pm

=head1 SYNOPSIS

    my $sec = CLIO::UI::Chat::Security->new($chat);
    $sec->check_agent_messages($broker_client);
    $sec->_handle_agent_authorization($msg, $broker_client);
    $sec->display_agent_message($msg);

=head1 DESCRIPTION

Handles sub-agent messages, authorization requests from child agents,
and security prompt display. Extracted from CLIO::UI::Chat.

=cut

sub new {
    my ($class, $chat) = @_;
    return bless { chat => $chat }, $class;
}

=head2 check_agent_messages($broker_client)

Poll the broker for messages from sub-agents and handle them.
Returns 1 if any messages were processed.

=cut

sub check_agent_messages {
    my ($self, $broker_client) = @_;
    my $chat = $self->{chat};

    return 0 unless $broker_client;

    my $messages = eval { $broker_client->poll_user_inbox() };

    if ($@) {
        log_debug('Chat', "Failed to poll agent inbox: $@");
        return 0;
    }

    return 1 unless $messages && @$messages;

    # Peer bus messages have their own provenance and alert shape, built by
    # Chat::_poll_broker_events from the bus id inside content. Leave them
    # untouched here (not marked displayed, not alerted) so that poll still
    # sees them fresh; this path handles sub-agent messages only.
    my @other = grep {
        (($_->{type} || $_->{message_type} || '') ne 'peer_message')
    } @$messages;
    return 1 unless @other;

    # Skip messages already shown to the user. The broker does not clear
    # the inbox on read, so without this every tool call would reprint
    # the same message.
    my $fresh = $chat->can('_filter_undisplayed_messages')
        ? $chat->_filter_undisplayed_messages(\@other)
        : \@other;

    return 1 unless $fresh && @$fresh;

    my @auth_ids;

    for my $msg (@$fresh) {
        $chat->_note_agent_alert($msg) if $chat->can('_note_agent_alert');
        if ($msg->{type} eq 'authorization_request') {
            $self->_handle_agent_authorization($msg, $broker_client);
            push @auth_ids, $msg->{id} if $msg->{id};
        } else {
            $self->display_agent_message($msg);
        }
    }

    # Only authorization requests are acknowledged here. Ordinary agent
    # messages stay unread so the manager can review them through the
    # agent_operations 'inbox' operation.
    if (@auth_ids) {
        eval { $broker_client->acknowledge_messages(@auth_ids) };
    }

    return 1;
}

=head2 _handle_agent_authorization($msg, $broker_client)

Handle an authorization request from a child agent. Displays the security prompt
to the user and sends the response back through the broker.

=cut

sub _handle_agent_authorization {
    my ($self, $msg, $broker_client) = @_;
    my $chat = $self->{chat};

    my $from        = $msg->{from} || 'unknown';
    my $request_id  = $msg->{request_id};
    my $category    = $msg->{category} || 'unknown';
    my $description = $msg->{description} || 'unknown';
    my $risk_level  = $msg->{risk_level} || 'standard';
    my $flags       = $msg->{flags} || [];

    my $is_critical = ($risk_level eq 'critical');

    print "\a";

    my $theme_mgr = $chat->{theme_mgr};

    my $cat_label = {
        command_execution => 'Command',
        script_creation   => 'Script',
        web_fetch         => 'Web Request',
    }->{$category} || ucfirst($category);

    my $options = CLIO::Security::Consent::options_text(allow_label => 'category');

    my $decision = CLIO::Security::Consent::read_answer(
        caller  => 'ChatSecurity',
        prompt  => sub {
            if ($theme_mgr && $theme_mgr->can('get_security_prompt')) {
                my ($prompt_line, $input_line) = $theme_mgr->get_security_prompt(
                    $description,
                    $flags,
                    $options,
                );
                print "\n";
                if ($is_critical) {
                    print $chat->colorize('[WARN] CRITICAL RISK', 'error_message') . " ";
                }
                print $chat->colorize("[Agent: $from] ", 'CYAN');
                print "$cat_label Authorization\n";
                print "$prompt_line\n$input_line";
            } else {
                my @flag_parts;
                for my $flag (@{$flags || []}) {
                    push @flag_parts, "[$flag->{severity}] $flag->{description}";
                }
                my $flags_str = join(" | ", @flag_parts);
                print "\n";
                if ($is_critical) {
                    print "* CRITICAL RISK ";
                } else {
                    print "* Security ";
                }
                print "[Agent: $from] $cat_label | $description\n  $flags_str\n  $options: ";
            }
        },
    );
    my $approved = $decision eq 'deny' ? 0 : 1;
    my $grant_type = CLIO::Security::Consent::grant_type_for($decision);

    log_debug('Chat', "Agent auth response for $request_id: approved=$approved grant=$grant_type");

    eval {
        $broker_client->send_authorization_response(
            request_id => $request_id,
            approved   => $approved,
            grant_type => $grant_type,
        );
    };
    if ($@) {
        log_debug('Chat', "Failed to send authorization response: $@");
    }
}

=head2 display_agent_message($msg)

Display a single message from a sub-agent with proper formatting.

=cut

sub display_agent_message {
    my ($self, $msg) = @_;
    my $chat = $self->{chat};

    my $from = $msg->{from} || 'unknown';
    my $type = $msg->{type} || 'generic';
    my $content = $msg->{content} || '';

    my $color;
    if ($type eq 'question') {
        $color = 'YELLOW';
    } elsif ($type eq 'blocked') {
        $color = 'RED';
    } elsif ($type eq 'complete') {
        $color = 'GREEN';
    } else {
        $color = 'CYAN';
    }

    my $agent_label = uc($from);
    print $chat->colorize("$agent_label: ", $color);

    my $max_content_length = 2000;
    if (ref($content) eq 'HASH') {
        print "\n";
        for my $key (sort keys %$content) {
            next unless defined $content->{$key};
            my $val = $content->{$key};
            if (length($val) > $max_content_length) {
                $val = substr($val, 0, $max_content_length) . "... [truncated]";
            }
            print "  $key: $val\n";
        }
    } else {
        if (length($content) > $max_content_length) {
            $content = substr($content, 0, $max_content_length) . "... [truncated]";
        }
        print "$content\n";
    }

    if ($type eq 'question' || $type eq 'blocked') {
        print "\a";
        print $chat->colorize("  Reply with: \@$from <your-response>", 'DIM'), "\n";
    }
    print "\n";
}

1;