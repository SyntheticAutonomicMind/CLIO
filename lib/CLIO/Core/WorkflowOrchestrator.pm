# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::WorkflowOrchestrator;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use CLIO::UI::Terminal qw(box_char);
use CLIO::Core::Logger qw(log_error log_warning log_debug should_log);
use CLIO::Core::ErrorContext qw(classify_error format_error);
use CLIO::Util::TextSanitizer qw(sanitize_text sanitize_tool_output);
use CLIO::Util::JSONRepair qw(repair_malformed_json);
use CLIO::Util::AnthropicXMLParser qw(is_anthropic_xml_format parse_anthropic_xml_to_json);
use CLIO::UI::ToolOutputFormatter;
use CLIO::Core::ToolErrorGuidance;
use CLIO::Core::ConversationManager qw(
    load_conversation_history
    strip_messages_noise
    enforce_message_alternation
    generate_tool_call_id
    repair_tool_call_json
);
use CLIO::Core::API::MessageValidator qw(validate_and_truncate);
use CLIO::Core::PromptBuilder;
use CLIO::Core::ContextBuilder qw();
use CLIO::Core::MessageHistory qw(messages_to_prose_dynamic);
use CLIO::Util::JSON qw(encode_json decode_json safe_decode_json safe_encode_json);
use CLIO::Core::Diagnostics qw(dump_diagnostic deduplicate_paragraphs);
use CLIO::Core::API::ErrorHandler;
use CLIO::Core::API::RetryPolicy ();
use Encode qw(encode_utf8);  # For handling Unicode in JSON
use Time::HiRes qw(time sleep);
use Digest::MD5 qw(md5_hex);
use CLIO::Core::Interrupt qw(check pending clear set install_alrm_handler uninstall_alrm_handler with_alrm_handler);
use CLIO::Compat::Terminal qw(ReadKey ReadMode);  # Backward compat for legacy callers
use CLIO::Util::AtomicWrite qw(atomic_write);
use CLIO::Core::Defaults qw(DEFAULT_CONTEXT_WINDOW DEFAULT_MAX_RESPONSE_TOKENS);
use CLIO::Logging::ProcessStats;
use CLIO::Memory::YaRN ();  # YaRN methods are stateless; cached instance
use POSIX qw(strftime);
use feature 'state';

# Default ALRM interval (seconds) for interrupt scanning during tool execution.
# 250ms gives sub-second worst-case latency. Trade-off: 4x more wakeups per
# minute vs 1s. Cost is negligible (single non-blocking ReadKey per fire).
use constant INTERRUPT_ALRM_INTERVAL => 0.25;

# Default poll interval (milliseconds) for tools that need to check for
# interrupt during blocking I/O. Tools should call CLIO::Core::Interrupt::check()
# at least this often.
use constant INTERRUPT_POLL_INTERVAL_MS => 100;

# Safety net for unattended runs. This is the iteration cap applied when no
# explicit limit is configured and the agent is running non-interactively
# (--input, piped stdin, sub-agents, remote execution). 0 means unlimited
# and disables the cap entirely - see _resolve_max_iterations.
use constant DEFAULT_MAX_ITERATIONS => 200;

# ANSI color codes for terminal output - FALLBACK only when UI is unavailable
=encoding UTF-8

=head1 NAME

CLIO::Core::WorkflowOrchestrator - Autonomous tool calling workflow orchestrator

=head1 DESCRIPTION

Implements the main workflow loop for OpenAI-compatible tool calling.
This replaces pattern matching with tool use by the AI.

The orchestrator:
1. Sends user input to AI with available tools
2. Checks if AI requested tool_calls
3. Executes tools and adds results to conversation
4. Loops back to AI until it returns a final answer
5. Prevents infinite loops with max iterations
6. Evaluates workflow completion using CLIO::Core::WorkflowCompletion,
   an internal nudge guard that detects when the model stopped mid-workflow
   (empty response after tool activity, or API truncation). When the gate
   detects an incomplete state, it nudges the model with a continuation
   message (bounded to max_premature_stop_retries). When retries are
   exhausted, the workflow ends with whatever content exists — no error
   is surfaced to the user.

Based on SAM's AgentOrchestrator but simplified for CLIO.

=head1 SYNOPSIS

    use CLIO::Core::WorkflowOrchestrator;
    
    my $orchestrator = CLIO::Core::WorkflowOrchestrator->new(
        api_manager => $api_manager,
        debug => 1
    );
    
    my $result = $orchestrator->process_input($user_input, $session);
    print $result->{content};

=cut

# True when a tool allowlist value is the explicit tool-less sentinel. Shared by
# the constructor and the registration path so the CLI flag and the persisted
# config value are interpreted identically.
sub _tool_filter_none {
    my ($value) = @_;
    return 0 unless defined $value;
    return lc($value) eq 'none' ? 1 : 0;
}

sub new {
    my ($class, %args) = @_;
    
    my $self = {
        api_manager => $args{api_manager},
        session => $args{session},
        # Caller-imposed iteration cap. undef means "resolve from the
        # configured value and the run mode" - see _resolve_max_iterations.
        # 0 means unlimited.
        max_iterations_override => $args{max_iterations},
        debug => $args{debug} || 0,
        ui => $args{ui},  # Store UI reference for buffer flushing
        spinner => $args{spinner},  # Store spinner for interactive tools (interact)
        skip_custom => $args{skip_custom} || 0,  # Skip custom instructions (--no-custom-instructions)
        skip_ltm => $args{skip_ltm} || 0,        # Skip LTM injection (--no-ltm)
        skip_system_skills => $args{skip_system_skills} || 0,  # Skip system-install skills (--no-system-skills)
        non_interactive => $args{non_interactive} || 0,  # Non-interactive mode (--input flag)
        broker_client => $args{broker_client},   # Broker client for multi-agent coordination
        enable_tools => $args{enable_tools},     # Tool allowlist (comma-separated string or undef)
        disable_tools => $args{disable_tools},   # Tool blocklist (comma-separated string or undef)
        prompt_override => $args{prompt_override}, # System prompt name override
        # --no-log: suppress the on-disk log writers (ProcessStats, ToolLogger).
        # Session persistence is a separate axis, handled by Session::State.
        no_log => $args{no_log} || 0,
        consecutive_errors => 0,  # Track consecutive identical errors
        last_error => '',         # Track last error message
        max_consecutive_errors => 3,  # Break loop after 3 identical errors
    };
    
    bless $self, $class;

    # Let the credential egress guard ask before refusing a request whose
    # body carries a configured key. APIManager has no UI handle, so the
    # decision has to come from here. The closure reads ui/spinner lazily
    # because Chat sets them after construction and replaces the spinner
    # between turns.
    if ($args{api_manager} && $args{api_manager}->can('set_credential_egress_decider')) {
        $args{api_manager}->set_credential_egress_decider(sub {
            return $self->_decide_credential_egress(@_);
        });
    }

    # Initialize tool output formatter
    $self->{formatter} = CLIO::UI::ToolOutputFormatter->new(
        ui => $args{ui},
        non_interactive => $args{non_interactive},
    );
    
    # Store config reference for tool registration decisions
    $self->{config} = $args{config};

    # Resolve the tool-less request once, here, so tool registration and the
    # system prompt act on the same decision. --enable none is the explicit
    # form; an empty --enable is falsy and would otherwise fall through to
    # register-everything, and spelling out every name goes stale whenever a
    # tool is added. No tool is named 'none', so the sentinel cannot shadow one.
    $self->{no_tools} = _tool_filter_none($args{enable_tools})
        || _tool_filter_none($args{config} ? $args{config}->get('enabled_tools') : undef);
    log_debug('WorkflowOrchestrator',
        'Tool allowlist is "none" - session will run with no callable tools')
        if $self->{no_tools};

    # Resolve the effective iteration limit. This has to happen after the
    # config reference is stored, because the configured value is one of
    # the inputs to the resolution.
    $self->{max_iterations} = $self->_resolve_max_iterations($args{session});
    
    # Initialize tool registry
    require CLIO::Tools::Registry;
    $self->{tool_registry} = CLIO::Tools::Registry->new(debug => $args{debug});
    
    $self->_register_default_tools();

    # Initialize tool error guidance. It needs the registry so unknown-tool
    # errors can name the callables the model should have used, rather than
    # describing the correct shape in the abstract.
    $self->{error_guidance} = CLIO::Core::ToolErrorGuidance->new(
        debug         => $args{debug},
        tool_registry => $self->{tool_registry},
    );
    
    # Initialize tool executor (Task 4)
    require CLIO::Core::ToolExecutor;
    $self->{tool_executor} = CLIO::Core::ToolExecutor->new(
        session => $args{session},
        tool_registry => $self->{tool_registry},
        config => $args{config},  # Forward config for web search API keys
        ui => $args{ui},  # Forward UI for interact
        spinner => $args{spinner},  # Forward spinner for interactive tools
        broker_client => $args{broker_client},  # Forward broker client for coordination
        api_manager => $args{api_manager},  # Forward api_manager for current model info
        debug => $args{debug},
        no_log => $args{no_log} || 0,  # --no-log: suppress tool operation logs
        orchestrator => $self,  # Self-reference for cache invalidation (e.g. after skill operations)
    );
    
    # Initialize MCP (Model Context Protocol) manager
    eval {
        require CLIO::MCP::Manager;
        $self->{mcp_manager} = CLIO::MCP::Manager->new(
            config => $args{config},
            debug  => $args{debug},
        );
        my $mcp_connected = $self->{mcp_manager}->start();
        if ($mcp_connected > 0) {
            # Pass MCP manager to tool executor for MCP tool calls
            $self->{tool_executor}{mcp_manager} = $self->{mcp_manager};
        }
    };
    if ($@) {
        log_warning('WorkflowOrchestrator', "MCP initialization failed: $@");
    }
    
    # Initialize Plugin Manager
    eval {
        require CLIO::Core::PluginManager;
        $self->{plugin_manager} = CLIO::Core::PluginManager->new(
            config => $args{config},
            debug  => $args{debug},
        );
        my $loaded = $self->{plugin_manager}->load_plugins();
        if ($loaded > 0) {
            # Pass plugin manager to tool executor for plugin tool calls
            $self->{tool_executor}{plugin_manager} = $self->{plugin_manager};
        }
    };
    if ($@) {
        log_warning('WorkflowOrchestrator', "Plugin initialization failed: $@");
    }
    
    # Initialize prompt builder for system prompt construction
    my $enable_subagents = $self->{config} ? ($self->{config}->get('enable_subagents') // 1) : 1;
    my $auto_discover_skills = $self->{config} ? ($self->{config}->get('auto_discover_skills') // 1) : 1;
    # Read show_thinking here so PromptBuilder can include the
    # optional reasoning-steering paragraph when the user has chosen
    # to surface the thinking stream.
    #
    # Gate the steering paragraph on reasoning_mode='adaptive' AND
    # the model name matches the Anthropic family pattern
    # (sonnet/opus/haiku/fable/mythos). The Anthropic adaptive
    # summarizer genuinely needs the brief note (it collapses
    # trivial reasoning to empty otherwise); other providers' thinking
    # actively mis-trains when given the same instruction. reasoning_mode
    # alone is not enough - M3 also resolves to 'adaptive' but its
    # "adaptive" is the native reasoning format, not Anthropic's
    # summarizer-collapse case.
    my $show_thinking = $self->{config} ? ($self->{config}->get('show_thinking') // 0) : 0;
    my $needs_thinking_steering = 0;
    if ($show_thinking && $args{api_manager}) {
        eval {
            my $cur_model = $args{api_manager}->get_current_model();
            my $reasoning_mode = $args{api_manager}->_get_reasoning_mode($cur_model);
            if (defined $reasoning_mode && $reasoning_mode eq 'adaptive') {
                # Lazy require MCM - avoid hard dep at startup if not used
                require CLIO::Core::ModelCapabilitiesManager;
                my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
                # _anthropic_model_reasoning_mode returns 'adaptive'/'enabled'/undef.
                # Only 'adaptive' here means the model is in the Anthropic family
                # and its adaptive summarizer is the one that collapses trivially.
                my $family_mode = $mcm->_anthropic_model_reasoning_mode($cur_model);
                $needs_thinking_steering = 1 if defined $family_mode && $family_mode eq 'adaptive';
            }
        };
        if ($@) {
            log_debug('WorkflowOrchestrator', "Failed to compute needs_thinking_steering: $@");
        }
    }
    log_debug('WorkflowOrchestrator', "needs_thinking_steering=" . ($needs_thinking_steering ? '1' : '0')
        . " (show_thinking=" . ($show_thinking ? '1' : '0') . ")");
    $self->{prompt_builder} = CLIO::Core::PromptBuilder->new(
        debug           => $args{debug},
        skip_custom     => $self->{skip_custom},
        skip_ltm        => $self->{skip_ltm},
        skip_system_skills => $self->{skip_system_skills},
        non_interactive => $self->{non_interactive},
        tool_registry   => $self->{tool_registry},
        mcp_manager     => $self->{mcp_manager},
        api_manager     => $args{api_manager},  # Running-model id in the user context line
        prompt_override => $self->{prompt_override},
        enable_tools    => $self->{enable_tools},  # Tool allowlist (for --chat mode)
        sandbox         => ($self->{config} && $self->{config}->get('sandbox')) ? 1 : 0,
        sandbox_os_confined => ($self->{config} && $self->{config}->get('sandbox_os_confined')) ? 1 : 0,
        enable_subagents => $enable_subagents,
        auto_discover_skills => $auto_discover_skills,
        show_thinking   => $show_thinking,
        needs_thinking_steering => $needs_thinking_steering,
    );

    if ($auto_discover_skills) {
        my $skills_tool = $self->{tool_registry}
            && $self->{tool_registry}->has_tool('skill_operations');
        log_debug('WorkflowOrchestrator', $skills_tool
            ? 'Auto-discover skills enabled - skill catalog will be injected into system prompt'
            : 'Auto-discover skills enabled but the skill tool is not registered - no catalog will be injected');
    }
    
    # Initialize FileVault for targeted file backup and undo support
    eval {
        require CLIO::Session::FileVault;
        $self->{file_vault} = CLIO::Session::FileVault->new(
            debug => $args{debug},
        );
        log_debug('WorkflowOrchestrator', "FileVault initialized - undo always available");
    };
    if ($@) {
        log_debug('WorkflowOrchestrator', "FileVault failed to load: $@");
        $self->{file_vault} = undef;
    }
    
    # Ensure .gitignore is set up correctly for .clio/ (if in a git repo)
    eval {
        require CLIO::Util::GitIgnore;
        CLIO::Util::GitIgnore::ensure_clio_ignored();
    };
    log_debug('WorkflowOrchestrator', "GitIgnore check failed: $@") if $@;
    
    # Initialize process stats tracker
    $self->{process_stats} = CLIO::Logging::ProcessStats->new(
        session_id => ($args{session} && $args{session}->can('session_id'))
            ? $args{session}->session_id() : 'unknown',
        debug => $args{debug},
        persist => $args{no_log} ? 0 : 1,  # --no-log / --incognito
    );
    $self->{process_stats}->capture('session_start');
    
    log_debug('WorkflowOrchestrator', "Initialized with max_iterations=$self->{max_iterations}");

    if ($self->{skip_custom} || $self->{skip_ltm}) {
        log_debug('WorkflowOrchestrator', "Incognito flags: skip_custom=$self->{skip_custom}, skip_ltm=$self->{skip_ltm}");
    }
    
    return $self;
}

=head2 _resolve_max_iterations($session)

Resolve the effective agent iteration limit.

Precedence, highest first:

    1. A caller-imposed cap passed to the constructor. 0 means unlimited.
    2. A session-only override from "/api set max_iterations --session".
    3. A persisted user setting from "/api set max_iterations".
       0 means unlimited.
    4. DEFAULT_MAX_ITERATIONS for non-interactive runs (a safety net
       against runaway unattended agents), 0 (unlimited) for interactive.

The explicit-versus-unset distinction is load-bearing. 0 is falsy in
Perl, so a naive "!$max_iterations" test cannot tell an explicit 0
(unlimited) apart from an unset value, and would silently re-impose the
safety default. That contradiction is why an explicit "max_iterations 0"
could never disable the cap in non-interactive mode.

Arguments: $session (session object or undef)
Returns: integer iteration limit, 0 meaning unlimited

=cut

sub _resolve_max_iterations {
    my ($self, $session) = @_;

    # 1. Caller-imposed cap (tests, embedded programmatic use).
    return $self->{max_iterations_override}
        if defined $self->{max_iterations_override};

    # 2. Session-only override.
    my $session_value = $self->_session_max_iterations($session);
    return $session_value if defined $session_value;

    # 3. Persisted user setting.
    my $cfg = $self->{config};
    if ($cfg && $cfg->can('is_user_set') && $cfg->is_user_set('max_iterations')) {
        my $value = $cfg->get('max_iterations');
        return defined $value ? $value + 0 : 0;
    }

    # 4. Mode default.
    return $self->{non_interactive} ? DEFAULT_MAX_ITERATIONS : 0;
}

=head2 _session_max_iterations($session)

Read a session-only iteration limit override.

Reads the session state directly instead of going through the generic
session override helper, because that helper treats 0 as "clear the
override" - but 0 is a meaningful value here (unlimited).

Arguments: $session (session object or undef)
Returns: integer limit, or undef when no override is set

=cut

sub _session_max_iterations {
    my ($self, $session) = @_;

    return undef unless $session && $session->can('state');
    my $state = $session->state();
    return undef unless $state && ref($state->{api_config}) eq 'HASH';
    return undef unless exists $state->{api_config}{max_iterations};

    my $value = $state->{api_config}{max_iterations};
    return undef unless defined $value;
    return $value + 0;
}

=head2 _decide_credential_egress(\@labels, $what)

Ask the user what to do about a request body that carries a configured
credential. Returns C<'once'> to scrub the matched values from this
request, C<'all'> to do the same for the rest of the conversation, or
C<'deny'>.

Called from APIManager's egress guard through the decider installed in the
constructor. Denies without prompting when there is no terminal, when the
run is non-interactive, or when no UI is attached: those contexts cannot
present a choice, and the guard must not block on a prompt nobody sees.

The only grantable action is scrubbing. A credential in a body is never
sent raw on this path: the choice is between replacing it for one request,
replacing it for the conversation, and refusing. Because the value stays
in stored history, a conversation-wide grant is what keeps a poisoned
transcript from asking on every turn.

=cut

sub _decide_credential_egress {
    my ($self, $labels, $what) = @_;

    return 'deny' if $self->{non_interactive};
    return 'deny' unless -t STDIN;

    my $ui = $self->{ui};
    return 'deny' unless $ui && $ui->can('colorize');

    # Chat replaces the spinner between turns and the orchestrator's
    # reference is refreshed by SimpleAIAgent; prefer the UI's live one.
    my $spinner = $self->{spinner} || ($ui ? $ui->{spinner} : undef);

    require CLIO::Security::Consent;

    my @labels = @{ $labels || [] };
    my $label_text = join(', ', @labels) || 'configured credential';
    my $options = CLIO::Security::Consent::options_text(
        allow_label => 'this conversation',
        grantable   => 1,
    );

    my $decision = CLIO::Security::Consent::read_answer(
        caller    => 'CredentialEgress',
        spinner   => $spinner,
        grantable => 1,
        prompt    => sub {
            print "\n";
            print $ui->colorize('  SECURITY CHECK ', 'WARNING'), "\n\n";
            print "  The outbound $what body contains configured credential(s): $label_text\n";
            print "  Approving replaces those values with [REDACTED:label] before sending.\n";
            print "  The stored conversation is not modified; a conversation grant is\n";
            print "  remembered for this session only.\n";
            print "  $options: ";
        },
    );

    log_debug('WorkflowOrchestrator', "Credential egress decision: $decision ($label_text)");
    return $decision if $decision eq 'once' || $decision eq 'all';
    return 'deny';
}

# _looks_premature_stop retained as a deprecated compatibility shim.
# Delegates to the WorkflowCompletion evaluator for backward compatibility.
sub _looks_premature_stop {
    my ($self, $content, $tool_calls_count) = @_;

    # No tool activity -> never premature (preserve the old contract).
    return 0 unless $tool_calls_count && $tool_calls_count > 0;

    my @synthetic_calls;
    for (1..$tool_calls_count) {
        push @synthetic_calls, { name => 'unknown', operation => '', success => 1 };
    }

    require CLIO::Core::WorkflowCompletion;
    my $eval = CLIO::Core::WorkflowCompletion->new();
    my $result = $eval->evaluate(
        content      => $content,
        tool_calls   => \@synthetic_calls,
        api_response => {},
        retry_count  => 0,
    );

    return $result->{decision} eq 'complete' ? 0 : 1;
}

=head2 _register_default_tools

Register default tools (file_operations, etc.) with the tool registry.

=cut

sub _register_default_tools {
    my ($self) = @_;

    # Tools blocked for sub-agents (to prevent coordination issues and fork bombs)
    my %blocked_for_subagent = (
        'remote_execution' => 1,    # Cannot spawn remote work
        'agent_operations' => 1,    # Cannot spawn additional sub-agents
    );
    
    # Check if we're running as a sub-agent
    my $is_subagent = $self->{broker_client} ? 1 : 0;
    
    # Build tool enable/disable sets from CLI flags and config
    # CLI flags (--enable/--disable) override config values
    my %enabled_set;   # allowlist: only these tools if non-empty
    my %disabled_set;  # blocklist: skip these tools
    
    my $enable_str = $self->{enable_tools}
        || ($self->{config} ? $self->{config}->get('enabled_tools') : undef);
    my $disable_str = $self->{disable_tools}
        || ($self->{config} ? $self->{config}->get('disabled_tools') : undef);

    # --enable none is the explicit way to ask for a tool-less session. An
    # empty --enable argument is falsy and would fall through to
    # register-everything, and spelling out all twelve names is both verbose
    # and wrong the moment a tool is added. Resolved in new() as no_tools.
    my $no_tools = $self->{no_tools};

    # Under sandbox mode these tools answer every call with a refusal, so
    # registering them advertises capability the session does not have - the
    # system prompt tells the model that a listed tool can be used. Filtering
    # at registration is what --enable/--disable already does, and it keeps
    # the prompt and the wire honest about the sandbox.
    my %sandbox_blocked;
    if ($self->{config} && $self->{config}->get('sandbox')) {
        %sandbox_blocked = map { $_ => 1 }
            qw(web_operations remote_execution agent_operations code_intelligence);
        log_debug('WorkflowOrchestrator',
            'Sandbox: not registering ' . join(', ', sort keys %sandbox_blocked));
    }

    if ($enable_str) {
        %enabled_set = map { $_ => 1 } split(/\s*,\s*/, $enable_str);
        log_debug('WorkflowOrchestrator', "Tool allowlist: " . join(', ', sort keys %enabled_set));
    }
    if ($disable_str && !$enable_str) {
        %disabled_set = map { $_ => 1 } split(/\s*,\s*/, $disable_str);
        log_debug('WorkflowOrchestrator', "Tool blocklist: " . join(', ', sort keys %disabled_set));
    }
    
    # Helper: check if a tool should be registered
    my $should_register = sub {
        my ($tool_name) = @_;
        return 0 if $no_tools;
        if ($sandbox_blocked{$tool_name}) {
            log_debug('WorkflowOrchestrator', "Skipped $tool_name: blocked by sandbox mode");
            return 0;
        }
        if (%enabled_set) {
            return $enabled_set{$tool_name} ? 1 : 0;
        }
        if (%disabled_set) {
            return $disabled_set{$tool_name} ? 0 : 1;
        }
        return 1;  # Default: register
    };
    
    # Tool specs live in the registry so anything that needs to know the
    # emitted surface (prompt, recovery, loop detection) reads one list.
    my @default_tools = @{ CLIO::Tools::Registry->standard_tool_specs() };
    my @conditional_tools = @{ CLIO::Tools::Registry->conditional_tool_specs() };
    
    # Register standard tools
    for my $tool_def (@default_tools) {
        unless ($should_register->($tool_def->{name})) {
            log_debug('WorkflowOrchestrator', "Skipped $tool_def->{name}: filtered by --enable/--disable");
            next;
        }
        eval { (my $f = "$tool_def->{module}.pm") =~ s{::}{/}g; require $f };
        if ($@) {
            log_warning('WorkflowOrchestrator', "Failed to load $tool_def->{module}: $@");
            next;
        }
        # Pass session_dir for tools that need path authorization (FileOperations,
        # ApplyPatch, TerminalOperations). The session_dir is the working directory
        # from the session state, which is used by PathAuthorizer to determine if a
        # path is inside the allowed workspace or requires user authorization.
        my $tool_args = { debug => $self->{debug} };
        if ($tool_def->{name} eq 'file_operations'
            || $tool_def->{name} eq 'apply_patch'
            || $tool_def->{name} eq 'terminal_operations') {
            my $session_dir = '';
            if ($self->{session} && $self->{session}->can('working_directory')) {
                $session_dir = $self->{session}->working_directory || '';
            }
            if ($session_dir) {
                $tool_args->{session_dir} = $session_dir;
                log_debug('WorkflowOrchestrator', "Registered $tool_def->{name} with session_dir=$session_dir");
            } else {
                log_warning('WorkflowOrchestrator', "Registered $tool_def->{name} without session_dir — path authorization DISABLED for this tool");
            }
        }
        $self->{tool_registry}->register_tool(
            $tool_def->{module}->new(%$tool_args)
        );
    }
    
    # Register conditional tools (respect config switches AND enable/disable filtering)
    for my $tool_def (@conditional_tools) {
        unless ($should_register->($tool_def->{name})) {
            log_debug('WorkflowOrchestrator', "Skipped $tool_def->{name}: filtered by --enable/--disable");
            next;
        }
        
        # Check config-level feature switch
        my $config_enabled = $self->{config}
            ? $self->{config}->get($tool_def->{config_key})
            : 1;
        
        if (!$config_enabled) {
            log_debug('WorkflowOrchestrator', "Blocked $tool_def->{name}: disabled in config");
            next;
        }
        
        # Check sub-agent restriction
        if ($is_subagent && $tool_def->{subagent_blocked}) {
            log_debug('WorkflowOrchestrator', "Blocked $tool_def->{name}: sub-agent restriction");
            next;
        }
        
        eval { (my $f = "$tool_def->{module}.pm") =~ s{::}{/}g; require $f };
        if ($@) {
            log_warning('WorkflowOrchestrator', "Failed to load $tool_def->{module}: $@");
            next;
        }
        $self->{tool_registry}->register_tool(
            $tool_def->{module}->new(debug => $self->{debug})
        );
    }
    
    my $registered = $self->{tool_registry}->count_tools();
    log_debug('WorkflowOrchestrator', "Registered $registered tools (subagent=$is_subagent)");
}

=head2 process_input

Main workflow loop for tool calling.

Arguments:
- $user_input: User's request (string)
- $session: Session object with conversation history
- %opts: Optional parameters
  * on_chunk: Callback for streaming responses (receives content chunk and metrics)
  * on_system_message: Callback for system messages like rate limits (receives message string)

Returns:
- Hashref with:
  * success: Boolean
  * content: Final AI response
  * iterations: Number of iterations used
  * tool_calls_made: Array of tool calls executed
  * error: Error message (if failed)
  * metrics: Performance metrics (if streaming was used)

=cut

sub process_input {
    my ($self, $user_input, $session, %opts) = @_;
    
    # Protect against SIGPIPE from broken broker socket connections
    # This prevents crashes when the broker process dies or network fails
    local $SIG{PIPE} = 'IGNORE';
    
    # Extract callbacks
    my $on_chunk = $opts{on_chunk};
    my $on_system_message = $opts{on_system_message};  # Callback for system messages
    my $on_tool_call_from_ui = $opts{on_tool_call};  # Tool call tracker from UI
    my $on_tool_end_from_ui = $opts{on_tool_end};    # Tool end tracker from UI
    my $on_thinking = $opts{on_thinking};  # Callback for reasoning/thinking content
    my $image_attachments = $opts{image_attachments};  # Array of ImageAttachment objects

    # Build messages array (system prompt + history + user input) and tool definitions
    my ($messages_ref, $tools) = $self->_build_turn_context($user_input, $session, $image_attachments);
    my @messages = @$messages_ref;
    
    # Role-aware routing: if the active route uses a role-aware or intelligent
    # strategy, determine the work role for this turn and set up the runtime
    # candidate list before entering the main loop. This populates
    # model_candidates with the role's primary model + fallbacks so that
    # cycle_model() (in the ErrorHandler retry path) cycles within the role.
    if ($self->{api_manager} && $self->{api_manager}->can('prepare_routing_for_turn')) {
        my $resolved_role = $self->{api_manager}->prepare_routing_for_turn($user_input);
        if (defined $resolved_role) {
            log_debug('WorkflowOrchestrator', "Prepared role-aware routing for turn: role='$resolved_role'");
        }
    }
    
    # Main workflow loop
    my $iteration = 0;
    my @tool_calls_made = ();
    my $start_time = time();
    my $retry_count = 0;  # Track retries per iteration (prevents infinite loops)
    my $premature_stop_retries = 0;  # Track retries for premature workflow stops
    my $max_premature_stop_retries = 2;  # Max auto-retries for premature stops
    my $reduce_thinking = 0;  # Lower thinking effort on truncation-retry continuations
    my $max_output_tokens_override = 0;  # Capped output budget for truncation-retry continuations

    # Retry budgets. Read from config every turn so "/config set" takes
    # effect on the next request instead of requiring a restart.
    my $retry_cfg = $self->{config};
    my $max_retries = ($retry_cfg && $retry_cfg->can('get_retry_max_attempts'))
        ? $retry_cfg->get_retry_max_attempts
        : CLIO::Core::API::RetryPolicy::DEFAULT_MAX_ATTEMPTS();
    my $max_server_retries = ($retry_cfg && $retry_cfg->can('get_retry_max_server_attempts'))
        ? $retry_cfg->get_retry_max_server_attempts
        : CLIO::Core::API::RetryPolicy::DEFAULT_MAX_SERVER_ATTEMPTS();
    my $max_rate_limit_retries = ($retry_cfg && $retry_cfg->can('get_retry_max_rate_limit_attempts'))
        ? $retry_cfg->get_retry_max_rate_limit_attempts
        : CLIO::Core::API::RetryPolicy::DEFAULT_MAX_RATE_LIMIT_ATTEMPTS();
    
    # Session-level error budget: Limit total errors across all iterations
    # This prevents cascading failures from consuming the entire session
    my $session_error_count = $session->{_error_count} // 0;
    my $max_session_errors = 10;  # Hard limit per request processing
    
    # Re-resolve the iteration limit every turn so that
    # "/api set max_iterations" takes effect on the next turn instead of
    # requiring a restart.
    $self->{max_iterations} = $self->_resolve_max_iterations($session);

    # Fresh loop-detector state every turn: the detector tracks contiguous
    # read-only call runs within a single turn. Cross-turn repeats are
    # legitimate (re-running tests after edits in a later turn), so the
    # window must not carry over.
    $self->{tool_loop_detector}->reset() if $self->{tool_loop_detector};
    # Same rule for error-loop accounting. A turn that ended on a failure
    # must not leave counts that make the next turn's first attempt look
    # like a retry.
    $self->reset_tool_error_loop();

    my $max_iter = $self->{max_iterations};
    my $iter_limit_display = $max_iter ? $max_iter : 'unlimited';
    while (!$max_iter || $iteration < $max_iter) {
        $iteration++;

        # Clear interrupt pending flag at start of each iteration
        $self->{_interrupt_pending} = 0;

        # Clear any stale user_interrupted session flag from a previous iteration.
        # This prevents the flag from being left over if an interrupt was partially
        # handled in a previous cycle (e.g. detected during streaming but the
        # _handle_interrupt path was skipped due to error recovery).
        # Use Interrupt::clear() so both the session-state flag and the
        # package-level global flag are reset - leaving the global flag set
        # would cause pending() to return a false positive on the next
        # iteration and incorrectly short-circuit the interrupt check.
        if ($session && $session->state() && $session->state()->{user_interrupted}) {
            log_debug('WorkflowOrchestrator', "Clearing stale user_interrupted flag from previous iteration");
            CLIO::Core::Interrupt::clear(session => $session);
        } elsif (CLIO::Core::Interrupt::pending()) {
            # Global flag set but session flag not (e.g. HTTP.pm streaming
            # loop detected the interrupt without a session reference).
            CLIO::Core::Interrupt::clear(session => $session);
        }
        
        # Capture process stats at iteration boundary
        $self->{process_stats}->capture('iteration_start', { iteration => $iteration })
            if $self->{process_stats};
        
        log_debug('WorkflowOrchestrator', "Iteration $iteration/$iter_limit_display");

        # Check for user interrupt (any keypress)
        if ($self->_check_for_user_interrupt($session)) {
            $self->_handle_interrupt($session, \@messages);
            # Don't count this iteration - interrupt handling is free
            $iteration--;
        }

        # Messages that arrived while the model was working (a peer on the
        # inter-agent bus, a sub-agent reporting in) are recorded by the UI
        # as pending alerts. The model must see them before the next
        # request: a long autonomous turn must not run deaf, and the idle
        # and interact prompts only cover the moments the model stops.
        $self->_drain_pending_agent_alerts($session, \@messages);

        # Proactive trim: keep @messages within context budget on EVERY
        # iteration, including iteration 1. The projection in _build_turn_context
        # uses heuristic token estimates that can be inaccurate (especially for
        # local inference models where the resolved context_window may differ
        # from the runtime n_ctx). Running validate_and_truncate here is a
        # safety net: if the estimate was wrong and we're already over budget,
        # we trim before the API call instead of getting a 400 back.
        # validate_and_truncate pins the system prompt, first user message,
        # and last user message — it will not remove the current user input.
        my $pre_api_plan = {};
        my $trim_inputs = {
            active_task  => $self->{_active_task_for_trim} // '',
            active_todos => ($self->{_current_projection} ? $self->{_current_projection}{active_todos} : undef) || [],
            unresolved   => ($self->{_current_projection} ? $self->{_current_projection}{unresolved} : undef) || [],
            ltm_entries  => ($self->{_current_projection} ? $self->{_current_projection}{relevant_memory} : undef) || [],
        };
        if ($self->{api_manager}) {
            my $pre_count = scalar(@messages);
            my $model = $self->{api_manager}->get_current_model();
            my $caps = $self->{api_manager}->get_model_capabilities($model);
            my $trimmed = validate_and_truncate(
                messages           => \@messages,
                model_capabilities => $caps,
                tools              => $tools,
                token_ratio        => $self->{api_manager}{learned_token_ratio},
                config             => $self->{api_manager}{config},
                api_base           => $self->{api_manager}{api_base},
                debug              => $self->{debug},
                model              => $model,
                active_task        => $trim_inputs->{active_task},
                active_todos       => $trim_inputs->{active_todos},
                unresolved         => $trim_inputs->{unresolved},
                ltm_entries        => $trim_inputs->{ltm_entries},
                context_plan       => $pre_api_plan,
            );
            $self->{_pre_api_trim_plan} = ($pre_api_plan->{trimmed} ? $pre_api_plan : undef);
            if ($trimmed && scalar(@$trimmed) < $pre_count) {
                # DIAGNOSTIC: Dump state before and after proactive trim (CLIO_TRIM_DIAG=1 to enable)
                dump_diagnostic(
                    trigger     => 'trim',
                    phase       => 'proactive_before',
                    messages    => \@messages,
                    api_manager => $self->{api_manager},
                    iteration   => $iteration,
                    retry_count => $retry_count,
                    extra       => {
                        max_prompt_tokens => ($caps && $caps->{max_prompt_tokens}) || 'unknown',
                    },
                ) if $ENV{CLIO_TRIM_DIAG};
                @messages = @$trimmed;
                dump_diagnostic(
                    trigger     => 'trim',
                    phase       => 'proactive_after',
                    messages    => \@messages,
                    api_manager => $self->{api_manager},
                    iteration   => $iteration,
                    retry_count => $retry_count,
                    extra       => {
                        original_count => $pre_count,
                        trimmed_to     => scalar(@messages),
                    },
                ) if $ENV{CLIO_TRIM_DIAG};
                log_debug('WorkflowOrchestrator', "Proactive trim (pre-API): $pre_count -> " . scalar(@messages) . " messages");

                # No dynamic UC re-rendering after trim — the user context
                # (Working Directory, Language, Date) is cached per-minute by
                # PromptBuilder::get_user_context() and prepended to the user
                # input as a single user message at _build_turn_context
                # time. The compressed_tail (YaRN summary of dropped turns)
                # is included in the dynamic UC which is prepended to the
                # user message. It survives because the last user message
                # is pinned by MessageValidator::_role_based_tail_walk.
            }
        }

        # Enforce message alternation
        # Must be done before EVERY API call, as messages array is modified during tool calling
        my $provider = $self->{api_manager}->get_current_provider() || 'github_copilot';
        my $alternated_messages = enforce_message_alternation(\@messages, $provider, debug => $self->{debug});
        
        # Show busy indicator before API call if this is a continuation after tool execution
        # On first iteration, the spinner is already shown by Chat.pm before calling orchestrate()
        # On subsequent iterations (after tools), DON'T show "CLIO: " here - let streaming callback
        # decide whether to show it based on whether there's actual content or just tool calls
        if ($iteration > 1 && $self->{ui}) {
            # Show the busy indicator (spinner) without prefix
            # If there's content, the streaming callback will print "CLIO: " before it
            if ($self->{ui}->can('show_busy_indicator')) {
                $self->{ui}->show_busy_indicator();
                log_debug('WorkflowOrchestrator', "Showing busy indicator before API iteration $iteration");
            }
        }
        
        # Send to AI with tools (streaming required for GitHub Copilot quota headers)
        my $api_response = eval {
            # Use streaming mode always (GitHub Copilot requires stream:true for real quota data)
            # If no callback provided, use a no-op callback
            log_debug('WorkflowOrchestrator', "Using streaming mode (iteration $iteration)");
            
            # Provide a default no-op callback if none specified
            my $base_callback = $on_chunk || sub { };  # No-op callback
            
            # Wrap callback to check for user interrupt during streaming
            # With true streaming (data_callback), this fires for each SSE chunk
            # and allows interrupt detection within ~1 second during content generation
            my $callback = sub {
                my @args = @_;
                
                # Check for interrupt on each streaming chunk
                if (!$self->{_interrupt_pending} && $self->_check_for_user_interrupt($session)) {
                    $self->{_interrupt_pending} = 1;
                    log_debug('WorkflowOrchestrator', "Interrupt detected during streaming");
                    # Still deliver this chunk, but the flag will be checked after streaming completes
                }
                
                $base_callback->(@args);
            };
            
            # Define tool call callback to show tool names as they stream in
            my $tool_callback = sub {
                my ($tool_name) = @_;
                
                # Call UI callback if provided (Chat.pm tool display)
                if ($on_tool_call_from_ui) {
                    eval { $on_tool_call_from_ui->($tool_name); };
                    if ($@) {
                        log_debug('WorkflowOrchestrator', "UI callback error: $@");
                    }
                }
                
                # Also show in orchestrator context
                log_debug('WorkflowOrchestrator', "Tool called: $tool_name");
            };
            
            # DEBUG: Log messages being sent to API when debug mode is enabled
            if ($self->{debug}) {
                log_debug('WorkflowOrchestrator', "Sending to API: " . scalar(@$alternated_messages) . " messages");
                for my $i (0 .. $#{$alternated_messages}) {
                    my $msg = $alternated_messages->[$i];
                    log_debug('WorkflowOrchestrator', "API Message $i: role=" . $msg->{role});
                    if ($msg->{tool_calls}) {
                        log_debug('WorkflowOrchestrator', ", tool_calls=" . scalar(@{$msg->{tool_calls}}));
                        for my $tc (@{$msg->{tool_calls}}) {
                            log_debug('WorkflowOrchestrator', ", tc_id=" . (defined $tc->{id} ? $tc->{id} : "**MISSING**"));
                        }
                    }
                    if ($msg->{role} eq 'tool') {
                        log_debug('WorkflowOrchestrator', ", tool_call_id=" . (defined $msg->{tool_call_id} ? $msg->{tool_call_id} : "**MISSING**"));
                    }
                    log_debug('WorkflowOrchestrator', "");
                }
            }
            
            $self->{api_manager}->send_request_streaming(
                undef,  # No direct input (using messages)
                messages => $alternated_messages,  # Use alternation-enforced messages
                tools => $tools,
                tool_call_iteration => $iteration,  # Track iteration for billing
                on_chunk => $callback,
                on_tool_call => $tool_callback,
                on_thinking => $on_thinking,
                reduce_thinking => $reduce_thinking,
                max_output_tokens_override => $max_output_tokens_override,
                # The array was validated above with this plan. Alternation
                # rebuilds the messages; when it neither merged nor inserted
                # (same count) the APIManager can reuse the plan instead of
                # running the same token estimate a second time. The trim
                # inputs travel with it so a trim inside the API manager
                # compresses with the same task/todos/unresolved/LTM state.
                already_validated => ($pre_api_plan && %$pre_api_plan
                                      && scalar(@$alternated_messages) == scalar(@messages)) ? 1 : 0,
                context_plan      => $pre_api_plan,
                trim_context      => $trim_inputs,
            );
        };
        
        # Check for user interrupt after API call completes. The API
        # call can take 30-60+ seconds, so this is a critical check
        # point. Also check if interrupt was detected during streaming
        # (via _interrupt_pending flag).
        if ($self->{_interrupt_pending}) {
            # Interrupt was detected during streaming (the on_chunk
            # callback set _interrupt_pending when it saw the ALRM
            # flag). Call _handle_interrupt directly so the user gets
            # prompted via the interact tool on the first ESC instead
            # of having to press ESC repeatedly to bypass the short-
            # circuit in _check_and_handle_interrupt.
            $self->_handle_interrupt($session, \@messages);
            $self->{_interrupt_pending} = 0;
            $iteration--;  # Don't count this iteration
            next;
        }
        if ($self->_check_and_handle_interrupt($session, \@messages)) {
            $self->{_interrupt_pending} = 0;
            $iteration--;  # Don't count this iteration
            next;
        }
        
        # Capture payload before returning on API eval failure so the
        # session can be resumed via fast-path instead of falling back to
        # the rebuild path (which may diverge from what was sent to the API).
        if ($@) {
            my $error_class = classify_error($@);
            log_debug('WorkflowOrchestrator', "API error ($error_class): $@");
            return {
                success => 0,
                error => format_error($@, 'API request'),
                error_class => $error_class,
                iterations => $iteration,
                tool_calls_made => \@tool_calls_made
            };
        }
        
        # Check for API errors
        if (!$api_response || $api_response->{error}) {
            my $result = $self->_handle_api_error($api_response, {
                messages            => \@messages,
                retry_count         => \$retry_count,
                session_error_count => \$session_error_count,
                iteration           => $iteration,
                tool_calls_made     => \@tool_calls_made,
                session             => $session,
                on_system_message   => $on_system_message,
                max_retries         => $max_retries,
                max_server_retries  => $max_server_retries,
                max_session_errors  => $max_session_errors,
                max_rate_limit_retries => $max_rate_limit_retries,
                raw_user_input      => $self->{_raw_user_input} // '',
            });

            # Fatal - propagate return value from process_input
            if (ref($result) eq 'HASH') {
                # Capture payload before fatal error return so the session
                # can be resumed via fast-path on a later turn.
                return $result;
            }

            # Retryable - don't count this as a real iteration
            if ($result eq 'retry') {
                $iteration--;
            }

            # Both 'retry' and 'continue' proceed to next loop iteration
            next;
        }
        
        # API call succeeded - reset retry counter and clear session error count
        $retry_count = 0;
        $self->{consecutive_errors} = 0;
        $self->{last_error} = '';
        $self->{_bad_request_escalations} = 0;
        $session_error_count = 0;  # Reset on success to allow future errors
        delete $session->{_error_count} if $session;
        delete $session->{routing_attempts} if $session;  # Reset model routing counter on success
        delete $session->{provider_rate_limits} if $session;  # Clear per-provider rate limit cooldowns on success

        # Snapshot capture happens at the success-path return below, not here.
        # At this point @messages still reflects only what was sent to the API
        # for this iteration - the tool_results that _execute_tool_round will
        # append on the next line have not yet been merged in. Capturing here
        # would store a stale pre-tool state and cause the resume fast path
        # to drop the tool_results on the next turn (the divergence bug fixed
        # by moving snapshot capture to end-of-turn).

        # Record API usage for billing tracking
        if ($api_response->{usage} && $session) {
            if ($session->can('record_api_usage')) {
                # Get current model and provider from API manager (dynamic lookup)
                my $model = $self->{api_manager}->get_current_model();
                my $provider = $self->{api_manager}->get_current_provider();
                $session->record_api_usage($api_response->{usage}, $model, $provider);
                log_debug('WorkflowOrchestrator', "Recorded API usage: model=$model, provider=$provider");
            }
        }

        # Record how this request was budgeted and what filled it. The
        # numbers come from the code that enforced them, not from a
        # parallel estimate, so /context cannot disagree with the trim.
        $self->_record_context_stats($session, $api_response);
        
        # Accumulate performance metrics for /stats
        $self->_record_turn_metrics($api_response, $session);
        
        # Debug: Log API response structure
        if ($self->{debug}) {
            log_debug('WorkflowOrchestrator', "API response received");
            if ($api_response->{tool_calls}) {
                log_debug('WorkflowOrchestrator', "Tool calls detected: " . scalar(@{$api_response->{tool_calls}}));
            } else {
                log_debug('WorkflowOrchestrator', "No structured tool calls in response");
            }
        }
        
        # Extract text-based tool calls from content if no structured tool_calls
        # This supports models that output tool calls as text instead of using OpenAI format
        if (!$api_response->{tool_calls} || !@{$api_response->{tool_calls}}) {
            require CLIO::Core::ToolCallExtractor;
            my $extractor = CLIO::Core::ToolCallExtractor->new(
                debug       => $self->{debug},
                known_tools => $self->{tools} || [],
                registry    => $self->{tool_registry},
            );
            
            my $result = $extractor->extract($api_response->{content});
            
            if (@{$result->{tool_calls}}) {
                log_debug('WorkflowOrchestrator', "Extracted " . scalar(@{$result->{tool_calls}}) . " text-based tool calls (format: $result->{format})");
                
                # Update response to include extracted tool calls
                $api_response->{tool_calls} = $result->{tool_calls};
                # Update content to remove tool call text
                $api_response->{content} = $result->{cleaned_content};
            }
        }
        
        # Check if AI requested tool calls (structured or text-based)
        
        # Extract session naming marker from response content (regardless of tool calls)
        # The AI may include the marker in its first response alongside tool calls
        # Always strip the marker and always set the name (allows renaming during session)
        if ($session && $session->can('session_name')) {
            my $content = $api_response->{content} // '';
            my ($cleaned, $named) = $self->_extract_session_marker($content, $session);
            $api_response->{content} = $cleaned if $named;
        }

        if ($api_response->{tool_calls} && @{$api_response->{tool_calls}}) {
            my $tool_round = $self->_prepare_tool_round($api_response, \@messages, $session);
            unless ($tool_round) {
                next;  # All tool calls rejected - skip to next iteration
            }
            my @ordered_tool_calls = @{$tool_round->{ordered_tools}};
            my $assistant_msg_pending = $tool_round->{pending_msg};


            $self->_execute_tool_round(
                ordered_tools   => \@ordered_tool_calls,
                pending_msg     => \$assistant_msg_pending,
                messages        => \@messages,
                session         => $session,
                api_response    => $api_response,
                iteration       => $iteration,
                tool_calls_made => \@tool_calls_made,
                on_tool_end     => $on_tool_end_from_ui,
            );

            # Loop back - AI will process tool results
            next;
        }
        
        # No tool calls - use the WorkflowCompletion gate to detect whether
        # the model stopped prematurely. The gate only checks two things:
        #   - API finish_reason=length (token-limit truncation)
        #   - Empty response after tool activity (reasoning-only turn)
        # When the gate detects incompleteness and retries remain, we nudge
        # the model with a continuation message. When retries are exhausted,
        # the workflow ends gracefully with whatever content exists.
        # Transport-level truncation (no finish_reason, dropped connection)
        # is already handled upstream by APIManager as a retryable error.
        require CLIO::Core::WorkflowCompletion;
        my $completion_eval = CLIO::Core::WorkflowCompletion->new();

        # Strip [conversation] wrapper that APIManager adds to non-streaming
        # responses.
        my $eval_content = $api_response->{content} // '';
        $eval_content =~ s/^\[conversation\]//;
        $eval_content =~ s/\[\/conversation\]$//;
        $eval_content =~ s/^\s+|\s+$//g;

        my $eval = $completion_eval->evaluate(
            content       => $eval_content,
            api_response  => $api_response,
            tool_calls    => \@tool_calls_made,
            retry_count   => $premature_stop_retries,
            max_retries   => $max_premature_stop_retries,
        );

        if ($eval->{decision} ne 'complete') {
            # Workflow is not genuinely complete. If we still have retry
            # budget, nudge the model with an evidence-specific continuation.
            if (!$eval->{exhausted}) {
                $premature_stop_retries++;
                log_debug('WorkflowOrchestrator', "Workflow completion evaluation: decision=$eval->{decision}, blockers=[" . join(',', @{$eval->{blockers}}) . "]");
                log_debug('WorkflowOrchestrator', "Nudging model to continue (attempt $premature_stop_retries/$max_premature_stop_retries).");

                # On continuation after API truncation (finish_reason=length),
                # the model's output token budget was exhausted. Reduce both
                # the output token ceiling and thinking effort on the retry so
                # the model has room to produce remaining content instead of
                # hitting the same ceiling again.
                if (grep { $_ eq 'api_truncated' } @{$eval->{blockers} || []}) {
                    $reduce_thinking = 1;
                    # Use the actual completion tokens from the API response
                    # as a floor — the model already produced this many tokens,
                    # so the retry needs at least that much headroom. Cap the
                    # override at half the original budget so thinking (which
                    # consumed the rest) is squeezed out.
                    my $orig_max_out = $api_response->{usage}->{completion_tokens} // 0;
                    if ($orig_max_out > 0) {
                        $max_output_tokens_override = int($orig_max_out * 2);
                        log_debug('WorkflowOrchestrator',
                            "Setting max_output_tokens_override=$max_output_tokens_override (2x completed tokens) for truncation retry");
                    } else {
                        # No usage data — fall back to a conservative cap
                        $max_output_tokens_override = 4096;
                        log_debug('WorkflowOrchestrator',
                            "Setting max_output_tokens_override=$max_output_tokens_override (conservative fallback) for truncation retry");
                    }
                }

                # Save any partial content as assistant message (ephemeral -
                # not persisted to session; the next assistant message with
                # tool_calls will be saved by _execute_tool_round).
                my $content = $api_response->{content} // '';
                my $content_length = length($content);
                if ($content_length > 0) {
                    push @messages, {
                        role => 'assistant',
                        content => $content,
                    };
                }

                # Inject an evidence-specific continuation prompt as a NEW
                # user message. This message is intentionally NOT persisted to
                # session history — it lives only in the @messages array for
                # this API call. filter_continuation_prompts in
                # ConversationManager will strip it during context rebuilds
                # if it survives into a resumed session (defense in depth).
                my $continuation = $eval->{continuation} || 'Continue the work from where you stopped.';
                push @messages, {
                    role => 'user',
                    content => $continuation,
                };

                # Don't count this as a full iteration
                $iteration--;
                next;
            }

            # Retry budget exhausted. The premature-stop nudge is an
            # internal best-effort retry — when it doesn't resolve the issue
            # (usually a model that keeps emitting reasoning-only), end the
            # workflow with whatever content exists. Do NOT surface a
            # framework error to the user; the agent's final content is
            # the answer, whether it's complete or partial.
            log_debug('WorkflowOrchestrator', "Completion budget exhausted (decision=$eval->{decision}, blockers=[" . join(',', @{$eval->{blockers}}) . "])");

            my $final_content = $api_response->{content} || '';

            # End the workflow gracefully with whatever content exists.
            $premature_stop_retries = 0;
            $reduce_thinking = 0;
            $max_output_tokens_override = 0;

            # AI has final answer (even if partial)
            my $elapsed_time = time() - $start_time;

            log_debug('WorkflowOrchestrator', "Workflow ended after exhausted budget ($iteration iterations, ${elapsed_time}s)");

            # Capture final process stats
            $self->{process_stats}->capture('session_end', {
                iterations => $iteration,
                elapsed_time => sprintf("%.1f", $elapsed_time),
                tool_calls => scalar(@tool_calls_made),
                hit_limit => 1,
                completion_exhausted => 1,
            }) if $self->{process_stats};

            # Clean up response content
            $final_content =~ s/^\[conversation\]//;
            $final_content =~ s/\[\/conversation\]$//;
            $final_content =~ s/^\s+|\s+$//g;

            # Save final assistant text to session if we have tool activity
            if (@tool_calls_made > 0 && length($final_content) > 0 && $session && $session->can('add_message')) {
                eval {
                    my $sanitized = sanitize_text($final_content);
                    $session->add_message('assistant', $sanitized, {
                        reasoning_content  => $api_response->{reasoning_content}  // $api_response->{accumulated_reasoning},
                        reasoning_details  => $api_response->{reasoning_details},
                        reasoning_blocks   => $api_response->{reasoning_blocks},
                        responses_reasoning_items => $api_response->{responses_reasoning_items},
                    });
                };
                if ($@) {
                    log_warning('WorkflowOrchestrator', "Failed to save final assistant response: $@");
                }
            }

            return {
                success => 1,
                content => $final_content,
                iterations => $iteration,
                tool_calls_made => \@tool_calls_made,
                elapsed_time => $elapsed_time,
                messages_saved_during_workflow => (@tool_calls_made > 0) ? 1 : 0,
                reasoning_content => $api_response->{reasoning_content} // $api_response->{accumulated_reasoning},
                reasoning_details => $api_response->{reasoning_details},
                reasoning_blocks => $api_response->{reasoning_blocks},
                responses_reasoning_items => $api_response->{responses_reasoning_items},
            };
        }
        
        # Workflow is complete — reset the retry counter for the next turn.
        $premature_stop_retries = 0;
        $reduce_thinking = 0;
        $max_output_tokens_override = 0;
        
        # AI has final answer
        my $elapsed_time = time() - $start_time;
        
        log_debug('WorkflowOrchestrator', "Workflow complete after $iteration iterations (${elapsed_time}s)");
        
        # Capture final process stats
        $self->{process_stats}->capture('session_end', {
            iterations => $iteration,
            elapsed_time => sprintf("%.1f", $elapsed_time),
            tool_calls => scalar(@tool_calls_made),
        }) if $self->{process_stats};
        
        # Clean up response content
        my $final_content = $api_response->{content} || '';
        
        # Extract session naming marker before any other cleanup
        if ($session && $session->can('session_name')) {
            my ($cleaned, $named) = $self->_extract_session_marker($final_content, $session);
            $final_content = $cleaned if $named;
        }

        # Remove conversation tags if present
        $final_content =~ s/^\[conversation\]//;
        $final_content =~ s/\[\/conversation\]$//;
        $final_content =~ s/^\s+|\s+$//g;
        
        # Deduplicate repeated paragraphs within the response.
        # Models sometimes echo the same paragraph twice in a row, especially
        # after tool-calling workflows where they see their own prior output.
        $final_content = deduplicate_paragraphs($final_content);
        
        # Save the final assistant text response to session history.
        # During tool-calling workflows, _execute_tool_round saves intermediate
        # assistant+tool message pairs. But the FINAL text-only response (the one
        # that ends the loop) is not saved there - it exits through here.
        # Without this save, the final message is streamed to screen but never
        # persisted, causing context loss on the next turn.
        if (@tool_calls_made > 0 && length($final_content) > 0 && $session && $session->can('add_message')) {
            eval {
                my $sanitized = sanitize_text($final_content);
                # Persist thinking/reasoning metadata alongside the final text so
                # the next turn can replay it (Anthropic thinking continuity,
                # OpenAI Responses reasoning chaining, OpenRouter reasoning_details).
                $session->add_message('assistant', $sanitized, {
                    reasoning_content  => $api_response->{reasoning_content}  // $api_response->{accumulated_reasoning},
                    reasoning_details  => $api_response->{reasoning_details},
                    reasoning_blocks   => $api_response->{reasoning_blocks},
                    responses_reasoning_items => $api_response->{responses_reasoning_items},
                });
                log_debug('WorkflowOrchestrator', "Saved final assistant response to session (" . length($sanitized) . " chars)");
            };
            if ($@) {
                log_warning('WorkflowOrchestrator', "Failed to save final assistant response: $@");
            }
        }

        # Build result hash
        my $result = {
            success => 1,
            content => $final_content,
            iterations => $iteration,
            tool_calls_made => \@tool_calls_made,
            elapsed_time => $elapsed_time,
            # All messages are saved during workflow execution. This flag
            # prevents Chat.pm from saving duplicates.
            messages_saved_during_workflow => (@tool_calls_made > 0) ? 1 : 0,
            # Pass reasoning_content so Chat.pm can persist it when saving
            # the final assistant message for non-tool-calling turns.
            reasoning_content => $api_response->{reasoning_content} // $api_response->{accumulated_reasoning},
            reasoning_details => $api_response->{reasoning_details},
            reasoning_blocks => $api_response->{reasoning_blocks},
            responses_reasoning_items => $api_response->{responses_reasoning_items},
        };

        # Session is already saved via add_message calls in _execute_tool_round
        # and the final assistant save above.
        # Snapshot the exact @messages for fast-path resume on next session
        # startup. The snapshot includes everything the model just saw:
        # system prompt, history, user input, dynamic userContext, and all
        # assistant/tool/results from this turn. Stored in Session::State
        # and checked by _build_turn_context for trim decisions.

        # previous_response_id should ALWAYS be included when available (see APIManager.pm).
        # Skipping it for tool calls was causing unnecessary credit charges.

        # Include metrics if streaming was used
        if ($api_response->{metrics}) {
            $result->{metrics} = $api_response->{metrics};
        }

        return $result;
    }
    
    # Hit iteration limit
    my $elapsed_time = time() - $start_time;
    
    # Capture final process stats
    $self->{process_stats}->capture('session_end', {
        iterations => $iteration,
        elapsed_time => sprintf("%.1f", $elapsed_time),
        tool_calls => scalar(@tool_calls_made),
        hit_limit => 1,
    }) if $self->{process_stats};
    
    my $error_msg = sprintf(
        "Iteration limit (%d) reached after %.1fs. " .
        "To remove the limit, run: /api set max_iterations 0 (unlimited), " .
        "or set a higher number.",
        $self->{max_iterations},
        $elapsed_time
    );
    
    log_debug('WorkflowOrchestrator', "$error_msg");
    log_debug('WorkflowOrchestrator', "Tool calls made: " . scalar(@tool_calls_made));

    # Even on iteration-limit exit, capture the payload so a resume
    # picks up from the current state rather than rebuilding from
    # load_conversation_history (which may diverge and cause looping).

    return {
        success => 0,
        error => $error_msg,
        iterations => $iteration,
        tool_calls_made => \@tool_calls_made,
        elapsed_time => $elapsed_time
    };
}

=head2 _build_turn_context($user_input, $session)

Build the messages array and tool definitions for a new turn.
Handles vault snapshot, system prompt, history loading/trimming,
user message injection, image attachments, and MCP tool merging.

Returns: ($messages_arrayref, $tools_arrayref)

=cut

sub _build_turn_context {
    my ($self, $user_input, $session, $image_attachments) = @_;

    # Start a new vault turn before processing
    if ($self->{file_vault}) {
        my $turn_snapshot = eval { $self->{file_vault}->start_turn($user_input) };
        if ($turn_snapshot) {
            if ($session && ref($session) && $session->can('state')) {
                my $state = $session->state();
                $state->{last_turn_id} = $turn_snapshot;
                $state->{turn_history} ||= [];
                push @{$state->{turn_history}}, {
                    turn_id => $turn_snapshot,
                    timestamp => time(),
                    user_input => substr($user_input, 0, 100),
                };
                if (@{$state->{turn_history}} > 20) {
                    splice(@{$state->{turn_history}}, 0, @{$state->{turn_history}} - 20);
                }
            }
            $self->{tool_executor}{file_vault} = $self->{file_vault};
            $self->{tool_executor}{vault_turn_id} = $turn_snapshot;
            log_debug('WorkflowOrchestrator', "FileVault turn started: $turn_snapshot");
        } elsif ($@) {
            log_debug('WorkflowOrchestrator', "FileVault turn start failed: $@");
        }
    }

    # Build tool definitions.
    my $tools = $self->_build_tools_for_api();

    log_debug('WorkflowOrchestrator', "Processing input: '$user_input'");

    # Build messages: system prompt + history + user input
    my @messages = ();

    my $system_prompt = $self->{prompt_builder}->build_system_prompt($session);
    push @messages, { role => 'system', content => $system_prompt };
    log_debug('WorkflowOrchestrator', "Added system prompt with tools (" . length($system_prompt) . " chars)");

    # context_files are folded into the dynamic userContext block below
    # via context_files_block in the projection, so they sit at the
    # recency anchor without polluting the cache-stable prefix.

    # Get model capabilities for token budget sync
    my $model_caps = $self->{api_manager}
        ? ($self->{api_manager}->get_model_capabilities() || {})
        : {};

    # Update session state's max_tokens to match model's actual context window.
    # This ensures State::add_message trims at the correct threshold instead
    # of the default 128k, which would underutilize large-context models.
    my $ctx_window = $model_caps->{max_context_window_tokens};
    log_debug('WorkflowOrchestrator', "State max_tokens check: ctx_window=" . ($ctx_window // 'undef') . ", session=" . (defined $session ? ref($session) : 'undef'));
    if ($ctx_window && $session && $session->can('state')) {
        my $state = $session->state();
        log_debug('WorkflowOrchestrator', "State object: " . (defined $state ? ref($state) . ", max_tokens=" . ($state->{max_tokens} // 'undef') : 'undef'));
        if ($state && ($state->{max_tokens} // 0) != $ctx_window) {
            $state->{max_tokens} = $ctx_window;
            log_debug('WorkflowOrchestrator', "Updated session max_tokens to $ctx_window (model context window)");
        }
    }

    # Also sync max_output_tokens so SessionState::add_message's internal
    # trim uses the correct output reserve. Without this, State falls
    # back to DEFAULT_MAX_OUTPUT_TOKENS (16K) regardless of the model's
    # actual output cap - critically wrong for models with large output
    # windows (e.g. MiniMax-M3 1M ctx / 128K output) where the 16K default
    # would over-trim dialog, or for models with small output caps where
    # 16K would under-reserve.
    if ($session && $session->can('state')) {
        my $state = $session->state();
        my $max_output = $model_caps->{max_output_tokens};
        if ($max_output && $state && ($state->{max_output_tokens} // 0) != $max_output) {
            log_debug('WorkflowOrchestrator',
                "Updated session max_output_tokens from " . ($state->{max_output_tokens} // 0) . " to $max_output");
            $state->{max_output_tokens} = $max_output;
        }
    }
    
    my $history = load_conversation_history($session, debug => $self->{debug});

    if ($history && @$history) {
        # messageHistory feature: noise-strip reasoning_content from
        # old assistant messages before the projection. This preserves
        # more of the actual conversation (user/assistant text + tool
        # results) at the same token cost. NO tail-walk drop here —
        # the full noise-stripped history reaches ContextBuilder, which
        # selects the recent window and compresses the rest via YaRN.
        # A pre-trim tail walk would drop old messages before the
        # projection can summarize them (permanent data loss). The
        # proactive _role_based_tail_walk enforces the token budget
        # with its own compression.
        $history = strip_messages_noise(
            $history,
            debug => $self->{debug},
        );
    }

    # Build the relevance-aware projection. This selects the anchor
    # turn (original substantive task), the most recent complete turn(s),
    # collapses repeated tool calls within each recent turn, scores LTM
    # entries against the current request, and prepares the structured
    # context. Raw $history is never mutated; the projection is discarded
    # after serialization.
    #
    # The projection always runs, including on the first turn when
    # history is empty. Build_projection handles empty anchor/turns
    # gracefully. The first turn still gets the user context (working
    # directory, language, datetime) via get_user_context(), which is
    # cached per-minute for byte stability.

    my $projection;

    my $ltm_entries = $self->{skip_ltm} ? [] : $self->_read_ltm_entries_for_projection($session);

    # The projection selects turns against the same budget the API call
    # will be held to: model prompt budget minus what is already committed
    # to the system prompt and the tool schema.
    require CLIO::Memory::TokenEstimator;
    my $prompt_budget = CLIO::Memory::TokenEstimator::compute_prompt_budget($model_caps);
    my $reserved_tokens = CLIO::Memory::TokenEstimator::estimate_tokens($system_prompt)
                        + CLIO::Memory::TokenEstimator::estimate_tools_tokens($tools);

    $projection = CLIO::Core::ContextBuilder::build_projection(
        history             => $history,
        user_input          => $user_input,
        active_task         => $self->_active_task_text($session, $user_input),
        active_todos        => $self->_read_active_todos_for_projection($session),
        ltm                 => $ltm_entries,
        unresolved          => $self->_collect_unresolved_state($history, $session),
        context_files_block => $self->_render_context_files_for_user_context($session),
        session             => $session,
        context_window      => $ctx_window,
        prompt_budget       => $prompt_budget,
        reserved_tokens     => $reserved_tokens,
    );

    # Push the projection's selected history (anchor + recent turns)
    # directly as role-based messages. The projection's `anchor` and
    # `turns` fields are already arrayrefs of role-based messages
    # (selected + deduped by build_projection); we just splice them
    # in. The user_context (CWD, Date, Lang) is prepended to the user
    # input as a single user message.
    #
   # Resulting message layout (ONE layout, every turn):
   #   [0]     system_prompt                        (cache-stable)
   #   [1..N]  anchor + recent turn messages         (role-based)
    #   [N+1]   user_context + dynamic UC + user_input   (single user msg)
    #   [N+2..] assistant/tool/final_assistant            (current turn)
    # The dynamic UC (active_todos, compressed_tail, context_files) is
    # prepended to the user message. It must NOT be a separate system
    # message placed between history and user input — that breaks
    # message ordering for OpenAI-compatible providers (tool_calling
    # breaks when system appears after history messages).
   #
   # user_context (CWD, Date, Lang) is cached per-minute by
   # PromptBuilder::get_user_context() — no per-iteration re-rendering,
   # no position drift. The user message is never re-positioned.

    # Dynamic UC (active_todos, compressed_tail, context_files) rendered
    # from the projection. Prepended to the user message below.
    my $dynamic_uc = '';

    if ($projection) {
        if (my $anchor = $projection->{anchor}) {
            if (ref($anchor) eq 'ARRAY' && @$anchor) {
                push @messages, @$anchor;
            }
        }
        # Push each recent turn's messages (latest 1-2 complete turns).
        # Each turn is an arrayref of role-based messages starting
        # with the user message; we splice them in directly.
        for my $turn (@{ $projection->{turns} || [] }) {
            next unless ref($turn) eq 'ARRAY' && @$turn;
            push @messages, @$turn;
        }

       # Inject the dynamic UC so the model has the compressed summary
       # of dropped turns, active todos, and context files. It is
       # prepended to the user message below, NOT pushed as a separate
       # system message — system-after-history breaks message alternation
       # and tool_calling for OpenAI-compatible APIs.
       $dynamic_uc = messages_to_prose_dynamic($projection);
        # Dynamic UC is prepended to the user message below, not pushed
        # as a separate system message — system-after-history breaks
        # message alternation and tool_calling for OpenAI-compatible APIs.
        if (length($dynamic_uc)) {
            log_debug('WorkflowOrchestrator', "Dynamic UC rendered (" . length($dynamic_uc) . " chars), will prepend to user message");
        }

        # Stash the projection on $self for interrupt handling.
        # The interrupt handler uses the stashed active_task to
        # build a cancel/continue message.
        $self->{_current_projection} = $projection;
        $self->{_active_task_for_trim} = $self->_active_task_text($session, $user_input);
        # Store the raw user input for use by the reactive trim path
        # (ErrorHandler::trim_for_token_limit -> _compress_dropped_for_recovery).
        # The reactive trim must never derive original_task from the RENDERED
        # user message content (which includes dynamic UC: compressed_tail,
        # todos, context files, LTM entries) — that would embed a YaRN summary
        # inside the new summary's "Current task:" line, creating a recursive
        # reference. The raw user input is the actual task the user typed.
        $self->{_raw_user_input} = $user_input;
        log_debug('WorkflowOrchestrator',
            "Added role-based history (" . scalar(@{$projection->{turns} || []}) . " recent turn(s))");
        log_debug('WorkflowOrchestrator', "Stashed projection for interrupt handling only");
    }
    # Projection is always built above, so this branch is unreachable.

   # User context (cached per-minute) + user input concatenated as a
   # SINGLE user message at a stable position. Context files are
   # rendered into the dynamic UC block above, not here.
   #
   # A fixed separator delimiter is inserted between the dynamic-UC
   # preamble and the actual user input. This helps the model cleanly
   # identify the boundary between framework context (CWD, todos, LTM,
   # thread summary) and the user's instruction — especially when the
   # user pastes terminal output that is structurally identical to
   # tool results from prior turns. The separator is deterministic:
   # it is present exactly when dynamic_uc has content, so the cache
   # stability of the preamble is unaffected (the preamble churns
   # per-turn anyway). For first-turn sessions with no dynamic UC,
   # the user input follows the user_context line directly (no
   # separator needed — user_context is cache-stable and the model
   # learns its format).
   my $user_context = $self->{prompt_builder}->get_user_context();
    my $user_message = $user_context;
    if (length($dynamic_uc)) {
        $user_message .= $dynamic_uc;
        $user_message .= "---\n\n";
    }
    $user_message .= $user_input;

  # Fold the canonical compaction artifact (compressed_tail) INTO the
  # user message for ALL providers (not as a separate system message).
  #
  # The compressed_tail is a YaRNA summary of projection-dropped turns.
  # It changes on every iteration of the tool-calling loop: new tool
  # results are appended to the current turn, which shifts the
  # projection window boundary, changing which turns are dropped and
  # therefore the content of the summary.
  #
  # If emitted as a separate <thread_summary> system message placed
  # BETWEEN the recent turn messages and the user message, it sits in
  # the MIDDLE of OpenRouter's cache-stable prefix. OpenRouter's
  # automatic prompt cache matches on the longest common message
  # prefix between consecutive requests — when this system message
  # differs (even by a single character, e.g. tool-operation counts in
  # the context_files header incrementing 27→28), the entire prefix
  # cache collapses, dropping cached_tokens from ~180K to ~25K.
  #
  # Folding the compressed_tail into the user message (prepended before
  # the dynamic UC / user input) places it at the END of the message
  # array. The cache prefix then extends through
  # [system_prompt, recent_turns] — the parts that are stable within a
  # session. Local-inference providers already used this fold path
  # (since commit 71446bd, for llama.cpp chat-template compatibility);
  # this unifies both paths.
  #
  # The <thread_summary> wrapper tags are still detected by the trim
  # paths' regexes regardless of whether they appear in a system
  # message or the user message, so the proactive trim can still find,
  # extract, and replace the compressed_tail to avoid duplicate
  # accumulation.
  if ($projection && (my $tail = $projection->{compressed_tail})) {
      if (length $tail) {
          $user_message = $tail . "\n\n" . $user_message;
          log_debug('WorkflowOrchestrator', "Folded thread_summary into user message" .
              " (compressed_tail: " . length($tail) . " chars)");
      }
  }
   push @messages, { role => 'user', content => $user_message };

    # If image attachments are present, convert user message to array-format content
    # Only build multimodal content if the model supports vision
    if ($image_attachments && @$image_attachments) {
        my $supports_vision = 0;
        if ($self->{api_manager} && $self->{api_manager}->can('model_supports_vision')) {
            $supports_vision = $self->{api_manager}->model_supports_vision();
        }
        
        if ($supports_vision) {
            my $last_msg = $messages[-1];
            if ($last_msg && $last_msg->{role} eq 'user') {
                my @content_parts = (
                    { type => 'text', text => $last_msg->{content} },
                );
                for my $attachment (@$image_attachments) {
                    my $part = $attachment->to_openai_part();
                    if ($part) {
                        push @content_parts, $part;
                        log_debug('WorkflowOrchestrator', "Added image attachment: " . $attachment->file_path);
                    }
                }
                $last_msg->{content} = \@content_parts;
            }
        } else {
            log_debug('WorkflowOrchestrator', "Model does not support vision - image attachments will be sent as text descriptions");
            # Append text descriptions of images to the user message instead
            my $last_msg = $messages[-1];
            if ($last_msg && $last_msg->{role} eq 'user') {
                my $descriptions = join("\n", map { $_->to_text_description() } @$image_attachments);
                $last_msg->{content} .= "\n\n$descriptions";
            }
        }
    }

    # Save user message to session history NOW (before processing)
    if ($session && $session->can('add_message')) {
        # Defense in depth: $user_input must be a string. Refs (hash/array) would
        # corrupt the session JSON and pollute the model's context. If we see one,
        # log it loudly and coerce to a stringified representation so the session
        # remains at least recoverable. The real fix is upstream (Chat.pm must not
        # leak ReadLine control signals), but this prevents silent corruption.
        if (ref $user_input) {
            log_error('WorkflowOrchestrator', sprintf(
                "BUG: user_input is a %s ref (not a string) - this indicates a ReadLine "
                . "control signal leaked into user input. Stringifying to preserve session.",
                ref $user_input
            ));
            if (ref $user_input eq 'HASH' && defined $user_input->{type}) {
                $user_input = "[INVALID INPUT: ReadLine control signal '$user_input->{type}' "
                    . "leaked into user input - this is a bug, please report]";
            } else {
                $user_input = "[INVALID INPUT: non-string ref of type " . ref($user_input) . "]";
            }
        }
        # Store text description of images for session history (not base64 data)
        my $history_content = $user_input;
        if ($image_attachments && @$image_attachments) {
            $history_content .= "\n\n" . join("\n", map { $_->to_text_description() } @$image_attachments);
        }
        $session->add_message('user', $history_content);
        log_debug('WorkflowOrchestrator', "Saved user message to session history (raw input)");

        # Derive a session name from the first user message. Marker-
        # based renames still work via _extract_session_marker when a
        # user explicitly emits one.
        if ($session->can('state') && $session->state()) {
            $session->state()->auto_name_session();
        }
    }

    # Tools already built at the top of _build_turn_context (needed for
    # fast-path signature check). Reuse here.
    log_debug('WorkflowOrchestrator', "Loaded " . scalar(@$tools) . " tool definitions");

    return (\@messages, $tools);
}

=head2 _build_tools_for_api($session)

Build the full tool definitions array including core tool registry + MCP
tools + plugin tools. Used by _build_turn_context for every turn.

Returns: Arrayref of tool definition hashes.

=cut

sub _build_tools_for_api {
    my ($self) = @_;

    my $tools = $self->{tool_registry}->get_tool_definitions();

    # MCP and plugin tools execute processes outside CLIO's path checks, and
    # both bridges refuse every call in sandbox mode. Publishing their
    # definitions would offer the model tools it cannot use.
    my $sandbox = ($self->{config} && $self->{config}->get('sandbox')) ? 1 : 0;
    if ($sandbox) {
        log_debug('WorkflowOrchestrator', 'Sandbox: omitting MCP and plugin tool definitions');
    }

    if ($self->{mcp_manager} && !$sandbox) {
        eval {
            require CLIO::Tools::MCPBridge;
            my $mcp_defs = CLIO::Tools::MCPBridge->generate_tool_definitions($self->{mcp_manager});
            if ($mcp_defs && @$mcp_defs) {
                for my $mcp_def (@$mcp_defs) {
                    push @$tools, {
                        type     => 'function',
                        function => {
                            name        => $mcp_def->{name},
                            description => $mcp_def->{description},
                            parameters  => $mcp_def->{parameters},
                        },
                    };
                }
                log_debug('WorkflowOrchestrator', "Added " . scalar(@$mcp_defs) . " MCP tool(s) to API definitions");
            }
        };
        log_warning('WorkflowOrchestrator', "MCP tool definition error: $@") if $@;
    }

    if ($self->{plugin_manager} && !$sandbox) {
        eval {
            require CLIO::Tools::PluginBridge;
            my $plugin_defs = CLIO::Tools::PluginBridge->generate_tool_definitions($self->{plugin_manager});
            if ($plugin_defs && @$plugin_defs) {
                for my $plugin_def (@$plugin_defs) {
                    push @$tools, {
                        type     => 'function',
                        function => {
                            name        => $plugin_def->{name},
                            description => $plugin_def->{description},
                            parameters  => $plugin_def->{parameters},
                        },
                    };
                }
                log_debug('WorkflowOrchestrator', "Added " . scalar(@$plugin_defs) . " plugin tool(s) to API definitions");
            }
        };
        log_warning('WorkflowOrchestrator', "Plugin tool definition error: $@") if $@;
    }

    return $tools;
}

=head2 invalidate_tool_cache

Invalidate the cached tool definitions. Call this when MCP servers or plugins
are added/removed, or when tool definitions change.

=cut

sub invalidate_tool_cache {
    my ($self) = @_;
    delete $self->{_current_projection};
    $self->{prompt_builder}->clear_prompt_cache() if $self->{prompt_builder};
    log_debug('WorkflowOrchestrator', "Projection and system prompt caches invalidated");
}


=head2 _capture_file_before

Snapshot file content before a write operation so we can show diffs after.

Returns a hashref with captured file paths and content, or undef if
not a diff-eligible operation.

=cut

# Operations that modify files and should show diffs
my %DIFF_OPERATIONS = (
    'file_operations' => {
        'write_file'           => 'path',
        'replace_string'       => 'path',
        'multi_replace_string' => 'replacements',
        'append_file'          => 'path',
        'insert_at_line'       => 'path',
    },
);

# Execute a round of tool calls: flush UI, iterate tools, save results.
#
# Called after _prepare_tool_round returns the ordered tool list.
# Handles: interrupt checks, UI headers/transitions, diff display,
# error enhancement, session persistence (atomic assistant+tool saves),
# and periodic checkpoints.
#
# Args (hash):
#   ordered_tools  => \@ordered_tool_calls
#   pending_msg    => \$assistant_msg_pending  (scalar ref - cleared on first save)
#   messages       => \@messages               (arrayref - pushed to)
#   session        => $session                 (object or undef)
#   api_response   => $api_response            (for content)
#   iteration      => $iteration               (integer)
#   tool_calls_made => \@tool_calls_made       (arrayref - pushed to)
#   on_tool_end    => $callback                (coderef or undef)
#
sub _execute_tool_round {
    my ($self, %args) = @_;

    my $ordered_tools   = $args{ordered_tools};
    my $pending_msg_ref = $args{pending_msg};     # scalar ref
    my $messages        = $args{messages};         # arrayref
    my $session         = $args{session};
    my $api_response    = $args{api_response};
    my $iteration       = $args{iteration};
    my $tool_calls_made = $args{tool_calls_made};  # arrayref
    my $on_tool_end     = $args{on_tool_end};

    # Flush UI streaming buffer BEFORE executing any tools
    if ($self->{ui} && $self->{ui}->can('flush_output_buffer')) {
        log_debug('WorkflowOrchestrator', "Flushing UI buffer before tool execution");
        $self->{ui}->flush_output_buffer();
    }
    STDOUT->flush() if STDOUT->can('flush');
    $| = 1;

    # Signal tool execution mode to UI
    $self->{ui}->begin_tool_execution() if $self->{ui};

    # Pre-analyze tool calls to know how many of each tool type will execute
    my %tool_call_count;
    foreach my $i (0..$#$ordered_tools) {
        my $tool = $ordered_tools->[$i]->{function}->{name} || 'unknown';
        $tool_call_count{$tool}++;
    }

    my $first_tool_call = 1;
    my $current_tool = '';

    for my $i (0..$#$ordered_tools) {
        # Check for user interrupt between tool executions
        if ($self->{_interrupt_pending}) {
            # Interrupt detected during a previous streaming chunk - handle
            # it directly (same fix as the post-API-call check above).
            $self->_handle_interrupt($session, $messages);
            $self->{_interrupt_pending} = 0;
            last;
        }
        if ($self->_check_and_handle_interrupt($session, $messages)) {
            log_debug('WorkflowOrchestrator', "Interrupt detected between tool executions, skipping remaining tools");
            last;
        }
        
        # Check for pending authorization requests from child agents
        # This allows the primary to service auth prompts even during its own tool loop
        $self->_check_authorization_requests();

        # Render live agent activity so the user can see what child
        # agents are doing while the manager is still working.
        $self->_poll_agent_activity();

        my $tool_call = $ordered_tools->[$i];
        # Dispatch uses the canonical tool that owns the callable; display,
        # logging, and the tool result use the name the model actually
        # emitted. Keeping them separate is what lets history stay faithful:
        # a file_search call is recorded and replayed as file_search, while
        # execution still reaches file_operations.
        my $tool_name = $tool_call->{_dispatch_name}
            // $tool_call->{function}->{name} // 'unknown';
        my $emitted_name = $tool_call->{_emitted_name} // $tool_name;
        my $tool_display_name = $self->_tool_display_name($tool_call, $emitted_name);

        log_debug('WorkflowOrchestrator', "Executing tool: $tool_name");

        # Handle first tool call: stop spinner, display unstreamed content
        if ($first_tool_call) {
            if ($self->{ui} && $self->{ui}->can('hide_busy_indicator')) {
                $self->{ui}->hide_busy_indicator();
            }
            if ($self->{spinner} && $self->{spinner}->can('stop')) {
                $self->{spinner}->stop();
            }
            log_debug('WorkflowOrchestrator', "Stopped spinner before tool output");

            my $content = $api_response->{content} // '';
            $content =~ s/^\s+|\s+$//g;
            log_debug('WorkflowOrchestrator', "First tool call - content: '" . substr($content, 0, 100) . "'");
            
            # If the model sent text content alongside tool_calls but streaming
            # didn't deliver it (or no streaming callback), display it now
            if (length($content) > 0 && $self->{ui}) {
                my $already_streamed = 0;
                if ($self->{ui}->can('streaming_controller')) {
                    my $sc = $self->{ui}->streaming_controller();
                    $already_streamed = $sc && $sc->first_chunk_received();
                }
                if (!$already_streamed) {
                    if ($self->{non_interactive}) {
                        # Machine-readable: emit [THINKING] or [CONTENT] tag
                        if ($content =~ /^<!--thinking-->/s) {
                            $content =~ s/^<!--thinking-->\s*//;
                            $content =~ s/<!--\/thinking-->\s*$//;
                            print "[THINKING] $content\n" if length($content) > 0;
                        } else {
                            print "[CONTENT] $content\n";
                        }
                        STDOUT->flush() if STDOUT->can('flush');
                    } else {
                        $self->{ui}->display_assistant_message($content);
                        print "\n";
                    }
                }
            }
            
            $first_tool_call = 0;
        }

        # Handle tool group transitions (new tool type starting)
        my $is_inline = ($self->{formatter}->get_tool_format() eq 'inline');
        my $tool_changed = ($tool_name ne $current_tool);
        
        if ($tool_changed) {
            $self->{ui}->clear_system_message_flag() if $self->{ui};
        }
        
        # Tool arguments for this round. Prefer _parsed_args: alias
        # resolution (_prepare_tool_round) injects
        # operation => 'grep_search' into _parsed_args and records the owning
        # tool in _dispatch_name, but the model's raw JSON never carried that
        # operation. Re-parsing function->{arguments} here used to discard it,
        # so $tool_operation was '' for every per-operation call. That
        # silently disabled diff capture for edits, the operation component of
        # tool-error loop signatures, and the success-loop detector.
        my $raw_args = $tool_call->{function}->{arguments};
        my $tool_args = ref($tool_call->{_parsed_args}) eq 'HASH'
            ? $tool_call->{_parsed_args}
            : (ref($raw_args) ? $raw_args : safe_decode_json($raw_args // '{}'));
        my $tool_operation = ($tool_args && $tool_args->{operation}) ? $tool_args->{operation} : '';
        
        # Skip display for internal-only operations and self-displaying tools
        my $suppress_display = ($tool_name eq 'terminal_operations' && $tool_operation eq 'validate')
                            || ($tool_name eq 'interact');
        
        # In inline mode, show a bullet for every tool call.
        # In box mode, only show header on tool group transitions.
        if (!$suppress_display && ($is_inline || $tool_changed)) {
            my $is_first_tool = ($current_tool eq '' && !$is_inline) || ($i == 0);
            my $is_continuation = ($is_inline && !$tool_changed && $current_tool ne '');
            $self->{formatter}->display_tool_header($tool_name, $tool_display_name, $is_first_tool, $is_continuation);
            $current_tool = $tool_name;
        }

        # For terminal_operations: show the command BEFORE execution
        my $pre_action_printed = 0;
        if ($tool_name eq 'terminal_operations' && !$suppress_display) {
            my $cmd_preview = ($tool_args && $tool_args->{command}) ? $tool_args->{command} : undef;
            if ($cmd_preview) {
                $self->{formatter}->display_action_detail($cmd_preview, 0, 0);
                $pre_action_printed = 1;
            }
        }
        # For apply_patch: extract file list from patch text for pre-action
        elsif ($tool_name eq 'apply_patch' && $tool_args && $tool_args->{patch}) {
            my @files;
            while ($tool_args->{patch} =~ /\*\*\* (?:Add|Update|Delete) File:\s*(.+)/g) {
                push @files, $1;
            }
            if (@files) {
                my $preview = @files == 1 ? $files[0] : scalar(@files) . " files";
                $self->{formatter}->display_action_detail("patching $preview", 0, 0);
                $pre_action_printed = 1;
            }
        }

        # Capture file state before write operations for diff display
        my $diff_before = $self->_capture_file_before($tool_name, $tool_operation, $tool_args);

        # Execute tool
        my $tool_result = $self->_execute_tool($tool_call);

        # Notify UI that tool execution is complete
        if ($on_tool_end) {
            eval { $on_tool_end->($tool_name); };
            log_debug('WorkflowOrchestrator', "UI on_tool_end callback error: $@") if $@;
        }

        # Extract action_description from tool result
        my $action_detail = '';
        my $result_data;
        my $is_error = 0;
        my $enhanced_error_for_ai = '';
        if ($tool_result) {
            $result_data = eval {
                ref($tool_result) eq 'HASH' ? $tool_result : decode_json($tool_result);
            };
            if ($result_data && ref($result_data) eq 'HASH') {
                if (exists $result_data->{success} && !$result_data->{success}) {
                    $is_error = 1;
                    my $error_msg = $result_data->{error} || 'Unknown error';
                    my $error_prefix = $tool_operation ? "$tool_operation: " : '';
                    $action_detail = $error_prefix . $self->{formatter}->format_error($error_msg);

                    # Enhanced error with schema guidance. Use the definition
                    # the model was actually shown: for a per-operation
                    # callable that is the narrow one, not the consolidated
                    # schema listing every parameter of every operation.
                    # The definition the model was shown is the emitted
                    # callable's narrow schema, not the grouping tool's
                    # consolidated one.
                    my $tool_def = $self->{tool_registry}->get_definition($emitted_name);
                    if (!$tool_def) {
                        my $tool_obj = $self->{tool_registry}->get_tool($tool_name);
                        if ($tool_obj && $tool_obj->can('get_tool_definition')) {
                            $tool_def = $tool_obj->get_tool_definition();
                        }
                    }

                    my $attempted_params = {};
                    if ($tool_call->{function}->{arguments}) {
                        eval { $attempted_params = decode_json($tool_call->{function}->{arguments}); };
                    }

                    # For interact tool errors, skip the enhanced error with
                    # schema reference — the user already sees the question they
                    # asked, and the error ("User cancelled", "timeout", etc.)
                    # doesn't need schema correction guidance. Just pass a
                    # concise message to the AI.
                    if ($tool_name eq 'interact') {
                        $enhanced_error_for_ai = $error_msg;
                    } else {
                        $enhanced_error_for_ai = $self->{error_guidance}->enhance_tool_error(
                            error => $error_msg,
                            tool_name => $emitted_name,
                            tool_definition => $tool_def,
                            attempted_params => $attempted_params
                        );
                    }

                    log_debug('WorkflowOrchestrator', "Enhanced error for AI: " . substr($enhanced_error_for_ai, 0, 100) . "...");
                } elsif ($result_data->{action_description}) {
                    $action_detail = $result_data->{action_description};
                } elsif ($result_data->{metadata} && ref($result_data->{metadata}) eq 'HASH' &&
                         $result_data->{metadata}->{action_description}) {
                    $action_detail = $result_data->{metadata}->{action_description};
                }
            }
        }

        # Fallback: if no action_detail, build one from tool args
        # Skip if pre-action was already printed (e.g. terminal_operations command)
        if (!$action_detail && $is_inline && !$pre_action_printed) {
            if ($tool_operation) {
                # Include key context args (path, host, query, etc.)
                my $ctx = '';
                for my $key (qw(path host query url pattern key name)) {
                    if ($tool_args && $tool_args->{$key}) {
                        $ctx = $tool_args->{$key};
                        last;
                    }
                }
                $action_detail = $ctx ? "$tool_operation: $ctx" : $tool_operation;
            } elsif ($tool_name eq 'apply_patch') {
                $action_detail = 'applying patch';
            }
        }

        # Display action detail
        my $printed_action = 0;
        # For tools with pre-action printed (apply_patch), convert the result's
        # action_description into expanded_content for hrule formatting
        if ($pre_action_printed && $action_detail && !$suppress_display && $tool_name eq 'apply_patch') {
            my $expanded_content;
            if ($result_data && ref($result_data) eq 'HASH') {
                $expanded_content = $result_data->{expanded_content} || [];
            }
            $expanded_content ||= [];
            # Use action_detail as expanded content line
            unshift @$expanded_content, $action_detail;
            $self->{formatter}->display_expanded_content($expanded_content);
            $printed_action = 1;
            $action_detail = undef;
        }
        elsif ($action_detail && !$suppress_display) {
            my $remaining_same_tool = 0;
            # In inline mode, each call has its own bullet, so remaining is 0
            if (!$is_inline) {
                for my $j ($i+1..$#$ordered_tools) {
                    my $other = $ordered_tools->[$j];
                    if (($other->{_emitted_name} // $other->{function}->{name}) eq $emitted_name) {
                        $remaining_same_tool++;
                    }
                }
            }

            my $expanded_content;
            if ($result_data && ref($result_data) eq 'HASH') {
                $expanded_content = $result_data->{expanded_content};
            }

            $self->{formatter}->display_action_detail($action_detail, $is_error, $remaining_same_tool, $expanded_content);
            $printed_action = 1;
        }

        # For tools that printed before execution (terminal_operations), show
        # expanded_content from the result (captured command output)
        if (!$printed_action && $pre_action_printed && $result_data && ref($result_data) eq 'HASH') {
            my $expanded_content = $result_data->{expanded_content};
            if ($expanded_content && ref($expanded_content) eq 'ARRAY' && @$expanded_content) {
                $self->{formatter}->display_expanded_content($expanded_content);
            }
        }

        # In inline mode, if no action detail was printed after the header,
        # close the line so the next tool header starts on a new line
        if ($is_inline && !$printed_action && !$pre_action_printed) {
            print "\n";
            STDOUT->flush() if STDOUT->can('flush');
        }

        # Display diff for file-writing operations
        if ($diff_before && !$is_error) {
            # Skip opening hrule if expanded_content with hrules was just displayed
            my $skip_open = ($tool_name eq 'apply_patch' && $printed_action);
            $self->_display_file_diff($diff_before, $tool_name, $tool_operation, $tool_args,
                $skip_open ? { skip_opening_hrule => 1 } : undef);
        }

        # Extract output for the AI
        my $ai_content = $tool_result;
        if ($is_error && $enhanced_error_for_ai) {
            $ai_content = $enhanced_error_for_ai;
        } elsif ($result_data && ref($result_data) eq 'HASH' && exists $result_data->{output}) {
            $ai_content = $result_data->{output};

            # Do NOT run session-marker extraction on interact output. The
            # user's raw reply is embedded inside the attribution frame
            # (_frame_user_reply), and a user discussing session management
            # could accidentally trigger a session rename. The AI can set
            # the session name itself via the normal text channel if needed.
            if ($tool_name ne 'interact' && $session && $session->can('session_name') && defined $ai_content) {
                my ($cleaned, $named) = $self->_extract_session_marker($ai_content, $session);
                if ($named) {
                    $ai_content = $cleaned;
                    log_debug('WorkflowOrchestrator', "Extracted session marker from tool output");
                }
            }
        }

        # Track tool calls made with structured metadata for completion evaluation.
        # The completion gate inspects success/error/exit_code to detect
        # unresolved failures; operation and exit_code enable verification
        # obligation detection (e.g. a failing test command).
        push @$tool_calls_made, {
            name => $tool_name,
            operation => $tool_operation,
            arguments => $tool_call->{function}->{arguments},
            result => $ai_content,
            success => !$is_error,
            error => $is_error ? ($result_data->{error} // '') : undef,
            exit_code => ($tool_name eq 'terminal_operations' && $result_data && defined $result_data->{exit_code})
                ? $result_data->{exit_code} : undef,
        };

        # Tool errors repeat for two different reasons, and telling them
        # apart matters: a model re-sending an identical call is stuck, while
        # a model trying a different fix for the same failure is working.
        # track_tool_error_loop counts both and returns a guidance note for
        # the model. It never ends the turn - the iteration budget is the
        # bound on a model that ignores the note.
        if ($is_error && $result_data && ref($result_data) eq 'HASH') {
            my $err_category = 'unknown';
            if ($self->{error_guidance} && $self->{error_guidance}->can('categorize_error')) {
                eval {
                    $err_category = $self->{error_guidance}->categorize_error(
                        $result_data->{error} // '',
                        $tool_name,
                    );
                };
                $err_category = 'unknown' if $@;
            }

            my $verdict = $self->track_tool_error_loop(
                tool        => $tool_name,
                operation   => $tool_operation,
                category    => $err_category,
                args_digest => $self->_tool_arguments_digest($tool_call),
                iteration   => $iteration,
            );
            if ($verdict->{guidance}) {
                $ai_content .= "\n\n" . $verdict->{guidance};
                log_debug('WorkflowOrchestrator',
                    "Tool error loop guidance injected "
                    . "(identical=$verdict->{identical}, same_mode=$verdict->{same_mode}, "
                    . "sig=$verdict->{sig})");
            }
        } else {
            # Reset loop tracking on a successful tool call.
            $self->reset_tool_error_loop();

            # Success-loop detection: successful read-only calls sharing a
            # loose signature (argument variations collapsed) with
            # near-identical results. The detector is a guidance provider:
            # it returns a note appended to the tool result the model
            # sees, and nothing else. It never ends the turn; the
            # iteration budget is the bound on a model that ignores the
            # note. An interact result means the user engaged, which is a
            # strategy change - clear the detector rather than track.
            if ($tool_name eq 'interact') {
                $self->{tool_loop_detector}->reset() if $self->{tool_loop_detector};
            } else {
                my $detector = $self->_get_tool_loop_detector();
                if ($detector) {
                    # Detection keys off the canonical name, but the note the
                    # model reads should name what it actually called. Phase 3
                    # records the owning tool in _dispatch_name, so $tool_name
                    # alone would report a legitimate file_search as
                    # 'file_operations'.
                    my $verdict = $detector->record_call(
                        $tool_name,
                        $tool_args,
                        $ai_content,
                        $tool_call->{_emitted_name},
                    );
                    if ($verdict->{guidance}) {
                        $ai_content .= "\n\n" . $verdict->{guidance};
                        log_debug('WorkflowOrchestrator',
                            "Tool success loop guidance injected "
                            . "(level=$verdict->{level}, count=$verdict->{count}, "
                            . "sig=$verdict->{sig})");
                    }
                }
            }
        }

        # A call whose arguments carry an impossible parameter name never had
        # the field the model meant to send, and the tool result alone cannot
        # say so: "missing blockedReason" is true of the parsed arguments and
        # false of what the model wrote. State the cause here, once, so the
        # model stops guessing at spellings.
        if (my $mangled = $tool_call->{_mangled_key}) {
            my $shown = $mangled;
            $shown = substr($shown, 0, 80) . '...' if length($shown) > 80;
            $ai_content .= "\n\nMALFORMED ARGUMENTS (from CLIO): the parameter name "
                . "'" . $shown . "' is not a valid name, and a quote or bracket inside "
                . "a name means a string value was parsed as a key - usually a stray "
                . "quote or a value written without its surrounding braces. Fields you "
                . "meant to send under that name never arrived. Re-send the call as one "
                . "well-formed JSON object whose keys are parameter names from the "
                . "schema.";
            log_debug('WorkflowOrchestrator',
                "Attached mangled-arguments note to $tool_name result");
        }

        # Tool output reaches the model as text it is expected to quote back.
        # Running the display sanitizer here would rewrite emoji and the
        # U+2300-U+2BFF ranges, so an apply_patch built from what the model
        # read could never match the file on disk. Only the invisible-character
        # filter applies, since that is a security boundary.
        my $sanitized_content = sanitize_tool_output($ai_content);
        $sanitized_content = "$sanitized_content" if defined $sanitized_content;

        # Add tool result to conversation
        push @$messages, {
            role => 'tool',
            tool_call_id => $tool_call->{id},
            name => $emitted_name,
            content => $sanitized_content
        };

        # Save tool result to session (atomic with assistant message on first result)
        if ($session && $session->can('add_message')) {
            eval {
                if ($$pending_msg_ref) {
                    $session->add_message(
                        'assistant',
                        $$pending_msg_ref->{content},
                        {
                            tool_calls => $$pending_msg_ref->{tool_calls},
                            reasoning_content => $$pending_msg_ref->{reasoning_content},
                            # Persist every reasoning format present on the
                            # pending message so providers can replay them on
                            # the next turn (Anthropic thinking, OpenAI
                            # Responses chaining, OpenRouter reasoning_details).
                            reasoning_details => $$pending_msg_ref->{reasoning_details},
                            reasoning_blocks  => $$pending_msg_ref->{reasoning_blocks},
                            responses_reasoning_items => $$pending_msg_ref->{responses_reasoning_items},
                        }
                    );
                    log_debug('WorkflowOrchestrator', "Saved assistant message with tool_calls to session (on first tool result)");
                    $$pending_msg_ref = undef;
                }

                # Save the tool result the model actually saw. For errors that
                # means the enhanced guidance with the schema help, plus any
                # diagnosis appended during this round (mangled arguments, loop
                # notes) - a resumed turn must not lose the explanation that
                # told the model what went wrong. Capped so a long run of
                # schema dumps cannot bloat the session file.
                my $session_content = $sanitized_content;
                if ($is_error && length($session_content) > 4096) {
                    $session_content = substr($session_content, 0, 4096)
                        . "\n... [truncated for session storage]";
                }
                $session->add_message(
                    'tool',
                    $session_content,
                    {
                        tool_call_id => $tool_call->{id},
                        tool_name => $tool_name,
                        # The callable the model emitted, before alias
                        # resolution rewrote it. Replay labels the header with
                        # this so a read_file does not render as file_operations.
                        emitted_name => ($tool_call->{_emitted_name}
                            && $tool_call->{_emitted_name} ne $tool_name)
                            ? $tool_call->{_emitted_name} : undef,
                        display_name => $tool_call->{_display_name},
                        action_description => ($action_detail && $action_detail ne '' && !$pre_action_printed)
                            ? $action_detail
                            : ($result_data->{action_description} || undef),
                        pre_action_description => $pre_action_printed
                            ? ($result_data && $result_data->{pre_action_description}
                                || ($tool_name eq 'terminal_operations' && $tool_args->{command})
                                || ($tool_name eq 'apply_patch' && $tool_args->{patch} && (join(',', $tool_args->{patch} =~ /\*\*\* (?:Add|Update|Delete) File:\s*(.+)/g))))
                            : undef,
                        expanded_content => ($result_data && $result_data->{expanded_content} && ref($result_data->{expanded_content}) eq 'ARRAY') ? $result_data->{expanded_content} : undef,
                        suppressed_display => $suppress_display ? 1 : 0,
                        is_error => $is_error ? 1 : 0,
                        error_message => $is_error ? ($result_data->{error} || '') : undef,
                    }
                );
                log_debug('WorkflowOrchestrator', "Saved tool result to session (tool_call_id=" . $tool_call->{id} . ")");
            };
            if ($@) {
                log_warning('WorkflowOrchestrator', "Failed to save tool result: $@");
            }
        }

        log_debug('WorkflowOrchestrator', "Tool result added to conversation");
    }

    # Signal end of tool execution to UI
    $self->{ui}->end_tool_execution() if $self->{ui};

    # Capture process stats after tool execution phase
    $self->{process_stats}->capture('after_tools', {
        iteration => $iteration,
        tool_count => scalar(@$ordered_tools),
    }) if $self->{process_stats};

    # Reset UI streaming state for next iteration
    if ($self->{ui} && $self->{ui}->can('reset_streaming_state')) {
        log_debug('WorkflowOrchestrator', "Resetting UI streaming state for next iteration");
        $self->{ui}->reset_streaming_state();
    }

    $self->{ui}->prepare_for_iteration() if $self->{ui};

    # Save session after each iteration
    if ($session && $session->can('save')) {
        eval {
            $session->save();
            log_debug('WorkflowOrchestrator', "Session saved after iteration $iteration (preserving tool execution history)");
        };
        if ($@) {
            log_warning('WorkflowOrchestrator', "Failed to save session after iteration: $@");
        }
    }

    # Checkpoint session progress to memory every 15 iterations
    if ($iteration % 15 == 0 && $session) {
        $self->_checkpoint_session_progress($session, $tool_calls_made, $iteration, $messages);
    }

    # Print newline to separate tool output from next iteration
    # Skip if last tool was interact (its output already provides separation)
    my $last_tool = @$ordered_tools ? ($ordered_tools->[-1]->{function}->{name} || '') : '';
    if ($last_tool ne 'interact') {
        print "\n";
        STDOUT->flush() if STDOUT->can('flush');
    }
}


# The label a tool call is shown under. The recorded label wins (replay
# uses the same value); otherwise the registry decides, so a callable whose
# tool sets a display_name (bus_send -> MESSAGE BUS) reads that way even if
# the call reached this point without the recording.
sub _tool_display_name {
    my ($self, $tool_call, $emitted_name) = @_;

    return $tool_call->{_display_name}
        if defined $tool_call->{_display_name} && length $tool_call->{_display_name};

    if ($self->{tool_registry}) {
        return $self->{tool_registry}->display_name_for($emitted_name // '');
    }

    my $label = uc($emitted_name // 'unknown');
    $label =~ s/_/ /g;
    return $label;
}


# Lazily create the success-loop detector. Kept on $self so the window
# survives across iterations within a turn; reset() is called at turn
# start and on interact.
sub _get_tool_loop_detector {
    my ($self) = @_;
    unless ($self->{tool_loop_detector}) {
        require CLIO::Core::ToolLoopDetector;
        $self->{tool_loop_detector} = CLIO::Core::ToolLoopDetector->new();
    }
    return $self->{tool_loop_detector};
}

=head2 track_tool_error_loop

Account for a failed tool call and return guidance for the model.

Two distinct patterns are tracked, because they mean different things:

=over 4

=item B<identical> - the same call (same tool, operation, error category,
and arguments) failed again. Re-sending the same input cannot produce a
different result. A note fires on the second identical failure and every
second one after that.

=item B<same_mode> - the same operation keeps failing the same way with
DIFFERENT arguments. The model is working the problem, so this is not a
loop; what it usually means is that the shape of the call is wrong (a
field name, a type, a format) and varying the values cannot fix it. A
note fires on the third such failure and every third one after that.

=back

The returned note is advisory. This method never ends the turn: a model
that ignores every note still runs until the iteration budget stops it.
Ending a turn is the orchestrator's decision, not the accounting's.

Arguments (hash):
    tool        - canonical tool name
    operation   - operation, may be empty
    category    - stable category from ToolErrorGuidance::categorize_error
    args_digest - digest of the arguments the tool received
    iteration   - current loop iteration (parallel calls in one iteration
                  are not sequential retries)

Returns a hashref:
    sig       - identical-retry signature
    identical - count of identical failures for sig
    same_mode - count of failures for this tool/operation/category
    guidance  - note to append to the error the model sees, or undef

=cut

sub track_tool_error_loop {
    my ($self, %args) = @_;

    my $tool      = $args{tool}      // 'unknown';
    my $operation = $args{operation} // '';
    my $category  = $args{category}  // 'unknown';
    my $digest    = $args{args_digest} // '';
    my $iteration = $args{iteration};

    my $st = $self->{_tool_error_loop} //= {
        by_sig         => {},
        by_mode        => {},
        last_sig       => undef,
        last_iteration => undef,
    };

    my $mode_sig = join('|', $tool, $operation, $category);
    my $sig      = join('|', $mode_sig, $digest);

    my $same_sig  = defined $st->{last_sig} && $st->{last_sig} eq $sig;
    my $same_iter = defined $st->{last_iteration} && defined $iteration
        && $st->{last_iteration} == $iteration;

    if ($same_sig && $same_iter) {
        # Parallel duplicate within one iteration: not a sequential retry.
    } elsif ($same_sig) {
        $st->{by_sig}{$sig}++;
        $st->{by_mode}{$mode_sig}++;
    } else {
        $st->{by_sig}{$sig} = 1;
        # A different signature is still another attempt at the same failure
        # mode, which is what by_mode measures.
        $st->{by_mode}{$mode_sig} = ($st->{by_mode}{$mode_sig} // 0) + 1;
    }

    $st->{last_sig}       = $sig;
    $st->{last_iteration} = $iteration;

    my $identical = $st->{by_sig}{$sig} // 0;
    my $same_mode = $st->{by_mode}{$mode_sig} // 0;

    my $verdict = {
        sig       => $sig,
        mode_sig  => $mode_sig,
        identical => $identical,
        same_mode => $same_mode,
        guidance  => undef,
    };

    # Identical repeats own the guidance channel while they continue. The
    # same-mode note claims the arguments differ, which is false once the
    # same call is being re-sent, so it must not fire in that state.
    if ($identical >= 2) {
        $verdict->{guidance} = $self->_error_identical_text($tool, $operation, $identical)
            if $identical % 2 == 0;
    } elsif ($same_mode >= 3 && $same_mode % 3 == 0) {
        $verdict->{guidance} = $self->_error_same_mode_text($tool, $operation, $category, $same_mode);
    }

    return $verdict;
}

=head2 reset_tool_error_loop

Clear error-loop accounting. Called on any successful tool call: the model
got something to work, so earlier failures no longer describe its state.

Returns: nothing.

=cut

sub reset_tool_error_loop {
    my ($self) = @_;
    delete $self->{_tool_error_loop};
    return;
}

=head2 _parameter_name_is_mangled

Report whether a parameter name could not have been written by a caller.

A stray quote in the arguments JSON starts a runaway string: everything
after it, up to the next quote, becomes part of the KEY NAME. The result
still parses as valid JSON, so every layer between the model and the tool
accepts it, and the tool then reports a missing field the model believes it
supplied. The model cannot see its own mangled payload, so it guesses at
field spellings and spirals.

Quotes, brackets, braces, backslashes, control characters, and leading or
trailing whitespace cannot appear in a parameter name. Hyphens, dots, and
internal spaces are left alone: some tools legitimately use them.

Arguments: $name
Returns: 1 when the name is impossible, 0 otherwise

=cut

sub _parameter_name_is_mangled {
    my ($self, $name) = @_;
    return 0 unless defined $name && length $name;
    return 1 if $name =~ /["'\[\]{}\\\x00-\x1f]/;
    return 1 if $name =~ /^\s/ || $name =~ /\s$/;
    return 0;
}

=head2 _find_mangled_key

Search parsed arguments for a parameter name that is impossible, so a
mangled payload is reported instead of silently ignored. Walks objects and
arrays to a bounded depth; returns the offending key or undef.

Arguments: $data (parsed arguments), $depth (internal)
Returns: offending key string, or undef

=cut

sub _find_mangled_key {
    my ($self, $data, $depth) = @_;
    $depth //= 0;
    return undef if $depth > 3;

    if (ref $data eq 'HASH') {
        for my $key (keys %$data) {
            return $key if $self->_parameter_name_is_mangled($key);
            my $found = $self->_find_mangled_key($data->{$key}, $depth + 1);
            return $found if defined $found;
        }
    } elsif (ref $data eq 'ARRAY') {
        for my $item (@$data) {
            my $found = $self->_find_mangled_key($item, $depth + 1);
            return $found if defined $found;
        }
    }
    return undef;
}

=head2 _tool_arguments_digest

Digest of the arguments a tool call carried, used to tell an identical
retry apart from a new attempt. Falls back to the parsed arguments when the
raw string is unavailable.

Digest::SHA is byte-oriented: a decoded wide character in the arguments
(box-drawing in a patch body, accented text, emoji) makes it die with
"Wide character in subroutine entry". The arguments a model sends are not
under our control, so that die was reachable from any failing tool call and
aborted the whole turn. Encoding first fixes the value, and the surrounding
eval keeps this diagnostic from ever being able to abort a turn: a digest
that cannot be computed degrades to '', which the loop tracker treats as an
unrecognized call rather than a repeat.

Arguments: $tool_call (hashref)
Returns: hex digest string, or '' when there is nothing to digest

=cut

sub _tool_arguments_digest {
    my ($self, $tool_call) = @_;
    return '' unless $tool_call && ref($tool_call) eq 'HASH';

    my $raw = $tool_call->{function}{arguments};
    if (!defined $raw || ref($raw)) {
        my $parsed = $tool_call->{_parsed_args};
        return '' unless $parsed && ref($parsed) eq 'HASH';
        $raw = safe_encode_json($parsed, '{}');
    }
    return '' unless defined $raw && length $raw;

    # Only strings carrying the UTF-8 flag need encoding. Leaving ASCII bytes
    # untouched keeps digests stable across the fix.
    my $bytes = utf8::is_utf8($raw) ? encode_utf8($raw) : $raw;

    require Digest::SHA;
    my $digest = eval { Digest::SHA::sha256_hex($bytes) };
    if ($@) {
        log_debug('WorkflowOrchestrator',
            "Tool arguments digest failed, loop tracking degraded for this call: $@");
        return '';
    }
    return $digest;
}

=head2 _error_identical_text

Note for a repeated identical tool call.

=cut

sub _error_identical_text {
    my ($self, $tool, $operation, $count) = @_;
    my $call = length($operation // '') ? "$tool $operation" : $tool;
    return "ERROR LOOP NOTICE (from CLIO): this is attempt #${count} of the identical "
         . "'$call' call - same arguments, same error. Re-sending the same input cannot "
         . "produce a different result, and the error above has not changed.\n"
         . "Change the input: a different field, a different value, or a different "
         . "operation. If the error names a field or a rule, copy the spelling from the "
         . "schema in this message exactly.";
}

=head2 _error_same_mode_text

Note for repeated failures of the same call with different arguments.

=cut

sub _error_same_mode_text {
    my ($self, $tool, $operation, $category, $count) = @_;
    my $call = length($operation // '') ? "$tool $operation" : $tool;
    # Deliberately does not claim "each with different arguments": this
    # channel also carries runs that mixed identical and varied attempts,
    # and a note that states something false is worse than a generic one.
    return "REPEATED FAILURE (from CLIO): ${count} calls to '$call' have now failed the "
         . "same way ('$category'). Varying what you send has not fixed it, so the "
         . "problem is the shape of the call, not the values.\n"
         . "Read the schema in the error above and change which fields you send, not just "
         . "what you put in them. Do not invent field names: a name the schema does not "
         . "list is rejected, never applied.";
}

# Validate, classify, and order tool calls from an API response.
#
# Performs:
#   1. JSON validation on each tool_call argument string
#   2. JSON repair for common malformations
#   3. Tool alias resolution (e.g., 'file_search' -> 'file_operations')
#   4. Argument parsing with Anthropic XML detection
#   5. Classification into blocking/serial/parallel categories
#   6. Ordering: other blocking -> serial -> parallel -> interact (last)
#
# Args:
#   $api_response - API response hashref with tool_calls array
#   $messages     - arrayref of conversation messages (may be appended to)
#   $session      - session object (for saving error results) or undef
#
# Returns:
#   undef - all tool calls rejected; caller should skip to next iteration
#   hashref with:
#     ordered_tools => \@ordered_tool_calls  (tool calls in execution order)
#     pending_msg   => $assistant_msg_pending (assistant message to save on first result)
#
sub _prepare_tool_round {
    my ($self, $api_response, $messages, $session) = @_;

    # Stash invalid-JSON tool_results here. Phase 1 fills this when it
    # rejects a tool_call whose arguments can't be parsed/repaired. Phase 2
    # flushes this AFTER pushing the assistant message so Anthropic's
    # tool_use/tool_result position-pairing check passes. Cleared at the
    # end of every call so no leak across iterations.
    $self->{_deferred_invalid_tool_results} = [];

    # Keep the calls as they arrived. If Phase 1 rejects all of them the
    # assistant message still has to carry them, or their rejection results
    # would be orphan tool_results that no provider accepts.
    my @incoming_tool_calls = @{ $api_response->{tool_calls} || [] };

    # ── Phase 1: Validate tool_call argument JSON ────────────────────
    my @validated_tool_calls = ();
    my $had_validation_errors = 0;

   for my $tool_call (@{$api_response->{tool_calls}}) {
      my $tool_name = $tool_call->{function}->{name} || 'unknown';

        # Guard: reject tool calls with suspicious names. When the model
        # is near the context window limit it can emit malformed output —
        # code fragments, regex patterns, or XML markup leak through as
        # the tool name. These pass JSON-argument validation (args like
        # {"key":"value"}) but produce a cascade of "Unknown tool" errors
        # that corrupt the conversation. A valid tool name is alphanumeric
        # plus underscore/hyphen only.
        unless ($tool_name =~ /^[a-zA-Z_][a-zA-Z0-9_-]*$/) {
           log_warning('WorkflowOrchestrator',
               "Rejecting tool call with suspicious name: '$tool_name' " .
               "(contains markup/regex/non-identifier chars - likely " .
               "model degradation near context limit)");
           $had_validation_errors = 1;
            push @{$self->{_deferred_invalid_tool_results}}, {
                role => 'tool',
                tool_call_id => $tool_call->{id},
                name => $tool_name,
                content => "ERROR: Tool call rejected — the tool name '$tool_name' is not a valid identifier. The model likely emitted malformed output. Retrying with a corrected request."
            };
            next;
        }
       my $arguments_raw = $tool_call->{function}->{arguments};

        # Defensive: some servers (e.g., llama.cpp) send arguments as a parsed
        # JSON object instead of a string.  Re-encode to a string if needed.
        if (ref($arguments_raw)) {
            log_debug('WorkflowOrchestrator',
                "Tool '$tool_name' arguments is " . ref($arguments_raw) . " - re-encoding to JSON string");
            $arguments_raw = safe_encode_json($arguments_raw, '{}');
            $tool_call->{function}->{arguments} = $arguments_raw;
        }

        my $arguments_str = $arguments_raw // '{}';

        my $arguments_valid = 0;
        my $parsed_args;
        eval {
            my $json_bytes = utf8::is_utf8($arguments_str) ? encode_utf8($arguments_str) : $arguments_str;
            $parsed_args = decode_json($json_bytes);
            $arguments_valid = 1;
        };

       if ($@) {
           my $error = $@;
           my $repaired = repair_tool_call_json($arguments_str, debug => $self->{debug});

           if ($repaired) {
               log_debug('WorkflowOrchestrator', "Repaired malformed JSON for tool '$tool_name'");
               $tool_call->{function}->{arguments} = $repaired;
                # Parse the repaired JSON once and stash it as _parsed_args
                # so execute_tool reuses it without re-parsing (and without
                # re-running repair_malformed_json, which is not idempotent:
                # double-repair on already-repaired JSON can corrupt it by
                # matching garbage-stripping patterns inside valid JSON).
                eval {
                    my $repaired_bytes = utf8::is_utf8($repaired) ? encode_utf8($repaired) : $repaired;
                    $tool_call->{_parsed_args} = decode_json($repaired_bytes);
                };
                if ($@) {
                    # Repaired JSON still doesn't parse — treat as unrepaired.
                    $tool_call->{_parsed_args} = undef;
                    log_debug('WorkflowOrchestrator', "Repaired JSON for '$tool_name' still failed to parse on second decode — rejecting");
                    push @{$self->{_deferred_invalid_tool_results}}, {
                        role => 'tool',
                        tool_call_id => $tool_call->{id},
                        name => $tool_name,
                        content => "ERROR: Tool call rejected due to invalid JSON in arguments. The repaired parameters could not be parsed. Please check JSON syntax."
                    };
                    $had_validation_errors = 1;
                    next;
                }
               push @validated_tool_calls, $tool_call;
           } else {
                $had_validation_errors = 1;
                log_debug('WorkflowOrchestrator', "Invalid JSON in tool call arguments for '$tool_name': $error");
                log_debug('WorkflowOrchestrator', "Malformed arguments: " . substr($arguments_str, 0, 200));
                log_debug('WorkflowOrchestrator', "Could not repair JSON for tool '$tool_name' - tool call will be skipped");

                # DEFER the tool_result push. The Phase-2 assistant message is
                # built with @validated_tool_calls only (no invalid tool_calls),
                # so pushing the tool_result BEFORE the assistant message
                # orphans the tool_result: Anthropic's "tool_use block must have
                # a corresponding tool_result in the next message" check fails
                # because the tool_result lands in a user message BEFORE any
                # assistant message carries the matching tool_use. Stash
                # here and flush after the assistant message lands.
                push @{$self->{_deferred_invalid_tool_results}}, {
                    role => 'tool',
                    tool_call_id => $tool_call->{id},
                    name => $tool_name,
                    content => "ERROR: Tool call rejected due to invalid JSON in arguments. The AI generated malformed parameters that could not be parsed. Please retry with valid JSON."
                };
            }
        } else {
            # A tool call's arguments are a JSON object of parameter names.
            # A model can emit a bare string or array here, which decodes
            # successfully and then dies on the first hash access - killing
            # the turn for a shape error the model could have been told about.
            unless (ref($parsed_args) eq 'HASH') {
                $had_validation_errors = 1;
                my $kind = ref($parsed_args) eq 'ARRAY' ? 'an array'
                    : ref($parsed_args) ? 'a ' . ref($parsed_args) . ' reference'
                    : defined $parsed_args ? 'a string' : 'null';
                log_warning('WorkflowOrchestrator',
                    "Rejecting tool call '$tool_name': arguments decoded to $kind, "
                    . "not an object");
                push @{$self->{_deferred_invalid_tool_results}}, {
                    role => 'tool',
                    tool_call_id => $tool_call->{id},
                    name => $tool_name,
                    content => "ERROR: The arguments for '$tool_name' decoded to "
                        . "$kind, but they must be a JSON object of parameter names. "
                        . "Nothing was executed.\n"
                        . "Re-send the call with an object, for example "
                        . "{\"path\": \"lib/foo.pm\"}.",
                };
                next;
            }

            # The JSON parsed, but a parameter name could not have been
            # written by a caller. That is the signature of a stray quote:
            # the rest of the payload became part of a key name, so the
            # intended field never arrived while every layer below accepts
            # the result as valid JSON. Record it and let the tool run - a
            # missing required parameter will fail on its own, and the
            # explanation is attached to whatever result the model gets.
            my $mangled = $self->_find_mangled_key($parsed_args);
            if (defined $mangled) {
                $tool_call->{_mangled_key} = $mangled;
                log_warning('WorkflowOrchestrator',
                    "Tool call '$tool_name' carries an impossible argument key "
                    . "'" . substr($mangled, 0, 80) . "' - arguments JSON is "
                    . "likely mangled by a stray quote");
            }

            # Stash parsed args for downstream reuse (avoids re-parsing in Phase 3 and ToolExecutor)
            $tool_call->{_parsed_args} = $parsed_args;
            push @validated_tool_calls, $tool_call;
        }
    }

    $api_response->{tool_calls} = \@validated_tool_calls;

    # All tool calls rejected
    if (@validated_tool_calls == 0) {
        log_debug('WorkflowOrchestrator',
            "All " . scalar(@incoming_tool_calls) . " tool calls were rejected - "
            . "reporting each rejection to the model");
        # The assistant message keeps the rejected calls so the rejection
        # results have a matching tool_use. Dropping them left the model with
        # a generic "I encountered an error" and no idea what was wrong with
        # its arguments; the reason was computed and then thrown away.
        push @$messages, {
            role       => 'assistant',
            content    => $api_response->{content} || '',
            tool_calls => [ @incoming_tool_calls ],
        };
        push @$messages, @{ $self->{_deferred_invalid_tool_results} || [] };
        $self->{_deferred_invalid_tool_results} = [];
        return undef;
    }

    log_debug('WorkflowOrchestrator', "Processing " . scalar(@validated_tool_calls) . " validated tool calls" .
        ($had_validation_errors ? " (some were rejected/repaired)" : "") . "\n");

    # ── Phase 2: Build assistant message ──────────────────────────────
    my $assistant_msg = {
        role => 'assistant',
        content => $api_response->{content},
        tool_calls => \@validated_tool_calls
    };
    if ($api_response->{reasoning_details}) {
        $assistant_msg->{reasoning_details} = $api_response->{reasoning_details};
        # Also set reasoning_content for DeepSeek API compatibility
        $assistant_msg->{reasoning_content} = $api_response->{reasoning_content} // $api_response->{accumulated_reasoning};
    }
    # Native providers (Anthropic, Google) capture thinking blocks with
    # signature / redacted_thinking / thoughtSignature for multi-turn round-trip.
    # The OpenAI-format providers carry reasoning_details; the native ones
    # carry reasoning_blocks. Both are persisted here and replayed by the
    # provider's convert_messages for the next turn.
    if ($api_response->{reasoning_blocks} && ref($api_response->{reasoning_blocks}) eq 'ARRAY') {
        $assistant_msg->{reasoning_blocks} = $api_response->{reasoning_blocks};
    }
    # Responses API: encrypted_content + phase for the next-turn replay
    # (used by Responses API endpoints like codex, gpt-5.x).
    if ($api_response->{responses_reasoning_items} && ref($api_response->{responses_reasoning_items}) eq 'ARRAY') {
        $assistant_msg->{responses_reasoning_items} = $api_response->{responses_reasoning_items};
    }
    push @$messages, $assistant_msg;

    # Flush deferred invalid-JSON tool_results now that the assistant
    # message has been pushed. Order matters: tool_result must come AFTER
    # the assistant message that carried the matching tool_use blocks.
    # Anthropic's pairing check is by position, so a tool_result before
    # any assistant with tool_use triggers a "tool_result for tool_use_id
    # N found in user message that doesn't immediately follow an
    # assistant message with that tool_use" error. Anthropic accepts
    # tool_results with no matching tool_use rather than rejecting.
    if ($self->{_deferred_invalid_tool_results} && @{$self->{_deferred_invalid_tool_results}}) {
        push @$messages, @{$self->{_deferred_invalid_tool_results}};
        $self->{_deferred_invalid_tool_results} = [];
    }

    # Delayed save: assistant message saved with first tool result to prevent orphans
    my $assistant_msg_pending = {
        role => 'assistant',
        content => $api_response->{content} // '',
        tool_calls => \@validated_tool_calls
    };
    if ($api_response->{reasoning_details}) {
        $assistant_msg_pending->{reasoning_details} = $api_response->{reasoning_details};
    }
    if ($api_response->{reasoning_content} || $api_response->{accumulated_reasoning}) {
        $assistant_msg_pending->{reasoning_content} = $api_response->{reasoning_content} // $api_response->{accumulated_reasoning};
    }
    if ($api_response->{reasoning_blocks} && ref($api_response->{reasoning_blocks}) eq 'ARRAY') {
        $assistant_msg_pending->{reasoning_blocks} = $api_response->{reasoning_blocks};
    }
    if ($api_response->{responses_reasoning_items} && ref($api_response->{responses_reasoning_items}) eq 'ARRAY') {
        $assistant_msg_pending->{responses_reasoning_items} = $api_response->{responses_reasoning_items};
    }

    log_debug('WorkflowOrchestrator', "Delaying save of assistant message with tool_calls until first tool result completes");

    # ── Phase 3: Resolve aliases and classify tools ───────────────────
    my @blocking_tools = ();
    my @serial_tools = ();
    my @parallel_tools = ();

    for my $tool_call (@{$api_response->{tool_calls}}) {
        my $tool_name = $tool_call->{function}->{name} || 'unknown';
        # Preserve the name the model emitted. ToolExecutor uses it for the
        # strict surface check. The canonical tool is recorded in
        # _dispatch_name, so function.name keeps the emitted name and the
        # history sent back to the provider stays faithful.
        $tool_call->{_emitted_name} = $tool_name;
        # The label the transcript shows for this call, recorded with the
        # call: replay then renders the same label even in a session where
        # the tool is not registered (bus_operations is conditional).
        $tool_call->{_display_name} = $self->_tool_display_name({}, $tool_name);

        # Resolve tool aliases
        # Must start as undef (NOT {}) so the unless() guard below fires
        # for non-alias tool calls. If initialized to {}, ref($params)
        # eq 'HASH' is already true and the guard skips populating
        # $params from _parsed_args, leaving $params empty for every
        # direct (non-alias) tool name (e.g. "file_operations" vs alias
        # "read_file").
        my $params;

        my $alias_info = $self->{tool_registry}->get_alias_info($tool_name);
        if ($alias_info) {
            log_debug('WorkflowOrchestrator', "Alias detected: '$tool_name' -> '$alias_info->{tool}' with operation='$alias_info->{operation}'");
            # Record the canonical tool for dispatch. Do NOT rewrite the
            # function name: this hashref is already in the assistant message,
            # and the history sent back to the provider must show the callable
            # the model actually called. Rewriting it made the model's own
            # transcript claim it called the grouping tool ("file_operations"
            # with {"pattern":"x"}), dropped _emitted_name on the way out, and
            # left the model unable to reason about its own tool calls.
            $tool_call->{_dispatch_name} = $alias_info->{tool};
            $tool_name = $alias_info->{tool};

            # Inject operation + alias defaults DIRECTLY into _parsed_args.
            # Phase 1 already repaired and parsed the JSON, so re-parsing from
            # the raw string (and re-running repair_malformed_json) is both
            # wasteful and dangerous: the decimal regex s/:(\s*)\.(\d)/:0.$2/g
            # matches inside string values and can corrupt already-valid JSON
            # like {"query":"error: .500 status"} -> {"query":"error: 0.500 status"}.
            my @inject_keys = grep { $_ ne 'tool' && $_ ne 'operation' } keys %$alias_info;
            my @inject_pairs = map { $_ => $alias_info->{$_} } @inject_keys;

            if ($tool_call->{_parsed_args} && ref($tool_call->{_parsed_args}) eq 'HASH') {
                # Fast path: Phase 1 already parsed the args. Inject into the
                # hash directly — NO re-parse, NO re-repair.
                $params = $tool_call->{_parsed_args};
                unless (exists $params->{operation}) {
                    $params->{operation} = $alias_info->{operation};
                }
                for my $pair (@inject_pairs) {
                    my ($k, $v) = @$pair;
                    $params->{$k} = $v unless exists $params->{$k};
                }
                log_debug('WorkflowOrchestrator', "Injected operation + extras into _parsed_args (no re-parse)");
            } else {
                # Fallback: _parsed_args was not set (defensive — Phase 1 should
                # always set it for validated tool calls). Parse once.
                $params = safe_decode_json($tool_call->{function}->{arguments} || '{}') || {};
                unless (exists $params->{operation}) {
                    $params->{operation} = $alias_info->{operation};
                }
                for my $pair (@inject_pairs) {
                    my ($k, $v) = @$pair;
                    $params->{$k} = $v unless exists $params->{$k};
                }
                $tool_call->{function}->{arguments} = encode_json($params);
                log_debug('WorkflowOrchestrator', "Injected operation + extras via string re-encode (fallback)");
            }
            # Sync _parsed_args so ToolExecutor (which prefers it) sees the
            # augmented params, not the stale pre-injection copy.
            $tool_call->{_parsed_args} = $params;
        }

        my $tool = $self->{tool_registry}->get_tool($tool_name);

        # Parse arguments for classification (reuse Phase 1 result when available)
        unless ($params && ref($params) eq 'HASH') {
            $params = {};
            if ($tool_call->{_parsed_args} && ref($tool_call->{_parsed_args}) eq 'HASH') {
                # Reuse pre-parsed args from Phase 1 validation (avoids redundant
                # JSON decode AND avoids re-running repair_malformed_json on
                # already-valid JSON, which is not idempotent).
                $params = $tool_call->{_parsed_args};
            } elsif ($tool_call->{function}->{arguments}) {
                # Fallback: _parsed_args was never set (shouldn't happen for
                # validated tool calls, but defensive). This is the ONLY path
                # that runs repair_malformed_json in Phase 3.
                eval {
                    my $json_str = $tool_call->{function}->{arguments};

                    if (is_anthropic_xml_format($json_str)) {
                        log_debug('WorkflowOrchestrator', "Detected Anthropic XML format, converting to JSON");
                        $json_str = parse_anthropic_xml_to_json($json_str, $self->{debug});
                        log_debug('WorkflowOrchestrator', "Converted XML to JSON: " . substr($json_str, 0, 300));
                    } else {
                        $json_str = repair_malformed_json($json_str, $self->{debug});
                        if ($self->{debug}) {
                            my $preview = substr($json_str, 0, 300);
                            log_debug('WorkflowOrchestrator', "Repaired JSON arguments (first 300 chars): $preview");
                        }
                    }

                    # decode_json expects BYTES (not Perl's internal UTF-8 character strings).
                    my $json_bytes = utf8::is_utf8($json_str) ? encode_utf8($json_str) : $json_str;
                    $params = decode_json($json_bytes);
                };
                if ($@) {
                    my $error = $@;
                    my $args_full = $tool_call->{function}->{arguments} || '';

                    log_error('WorkflowOrchestrator', "Failed to parse arguments for tool '$tool_name': $error");
                    log_error('WorkflowOrchestrator', "Full arguments:\n$args_full");

                    my $error_message = "JSON parsing failed for tool '$tool_name': $error\nArguments received:\n$args_full";

                    push @$messages, {
                        role => 'tool',
                        tool_call_id => $tool_call->{id},
                        name => $tool_name,
                        content => $error_message
                    };

                    if ($session && $session->can('add_message')) {
                        eval {
                            if ($assistant_msg_pending) {
                                $session->add_message(
                                    'assistant',
                                    $assistant_msg_pending->{content},
                                    { tool_calls => $assistant_msg_pending->{tool_calls} }
                                );
                                log_debug('WorkflowOrchestrator', "Saved assistant message with tool_calls to session (on error result)");
                                $assistant_msg_pending = undef;
                            }
                            $session->add_message(
                                'tool',
                                $error_message,
                                { tool_call_id => $tool_call->{id} }
                            );
                            log_debug('WorkflowOrchestrator', "Saved error tool result to session");
                        };
                        if ($@) {
                            log_debug('WorkflowOrchestrator', "Session save error (non-critical): $@");
                        }
                    }
                    next;
                }
            }
        }


        # Determine interactive status (parameter overrides metadata)
        my $is_interactive = 0;
        if (exists $params->{isInteractive}) {
            $is_interactive = $params->{isInteractive} ? 1 : 0;
            log_debug('WorkflowOrchestrator', "Tool $tool_name isInteractive parameter: $is_interactive");
        } elsif ($tool && $tool->{is_interactive}) {
            $is_interactive = 1;
            log_debug('WorkflowOrchestrator', "Tool $tool_name default is_interactive: $is_interactive");
        }

        my $requires_blocking = ($tool && $tool->{requires_blocking}) || $is_interactive;

        if ($tool) {
            if ($requires_blocking) {
                push @blocking_tools, $tool_call;
                log_debug('WorkflowOrchestrator', "Classified $tool_name as BLOCKING (interactive=$is_interactive)");
            } elsif ($tool->{requires_serial}) {
                push @serial_tools, $tool_call;
                log_debug('WorkflowOrchestrator', "Classified $tool_name as SERIAL");
            } else {
                push @parallel_tools, $tool_call;
                log_debug('WorkflowOrchestrator', "Classified $tool_name as PARALLEL");
            }
        } else {
            push @parallel_tools, $tool_call;
            log_debug('WorkflowOrchestrator', "Unknown tool $tool_name, treating as PARALLEL");
        }
    }

    # ── Phase 4: Order for execution ──────────────────────────────────
    # interact always last
    my @interact_tools = ();
    my @other_blocking_tools = ();

    for my $tool_call (@blocking_tools) {
        my $tool_name = $tool_call->{function}->{name} || 'unknown';
        if ($tool_name eq 'interact') {
            push @interact_tools, $tool_call;
        } else {
            push @other_blocking_tools, $tool_call;
        }
    }

    my @ordered_tool_calls = (@other_blocking_tools, @serial_tools, @parallel_tools, @interact_tools);

    log_debug('WorkflowOrchestrator', "Execution order: " . scalar(@other_blocking_tools) . " other blocking, " .
        scalar(@serial_tools) . " serial, " .
        scalar(@parallel_tools) . " parallel, " .
        scalar(@interact_tools) . " interact (LAST)\n");

    return {
        ordered_tools => \@ordered_tool_calls,
        pending_msg   => $assistant_msg_pending,
    };
}



# Extracted from process_input error handling block (lines 701-1430).
# Handles API errors: retryable (rate limit, server, token limit) and non-retryable.
#
# Args:
#   $api_response - the failed API response hashref
#   $ctx          - shared context hash with scalar refs for mutables:
#       messages            => \@messages       (arrayref, modified in place)
#       retry_count         => \$retry_count    (scalar ref, incremented/reset)
#       session_error_count => \$session_error_count (scalar ref)
#       iteration           => $iteration       (read-only integer)
#       tool_calls_made     => \@tool_calls_made (arrayref, read-only)
#       session             => $session          (object or undef)
#       on_system_message   => $callback         (coderef or undef)
#       max_retries         => $max_retries
#       max_server_retries  => $max_server_retries
#       max_session_errors  => $max_session_errors
#
# Returns:
#   'retry'    - retryable error handled; caller should decrement $iteration and next
#   'continue' - non-retryable error handled; caller should just next
#   hashref    - fatal error; caller should return this hashref from process_input
sub _handle_api_error {
    my ($self, $api_response, $ctx) = @_;

    # Delegates to CLIO::Core::API::ErrorHandler (extracted to reduce module size)
    my $result = CLIO::Core::API::ErrorHandler::handle_api_error($self, $api_response, $ctx);

    # If this was a retry/continue (not a fatal error), propagate the
    # retry reason to the APIManager's cache diagnostics so the next
    # request's fingerprint log shows why it was retried.
    # Only non-ref (string) results indicate retry/continue.
    if (!ref($result) && $self->{api_manager}) {
        my $reason = $api_response->{error_type} || 'unknown';
        $self->{api_manager}->{_last_retry_reason} = $result . ':' . $reason;
    }

    return $result;
}

sub _capture_file_before {
    my ($self, $tool_name, $operation, $args) = @_;
    
    return undef unless $args;
    
    # apply_patch captures handled separately (multiple files)
    if ($tool_name eq 'apply_patch') {
        return $self->_capture_patch_files_before($args);
    }
    
    my $op_info = $DIFF_OPERATIONS{$tool_name};
    return undef unless $op_info && $op_info->{$operation};
    
    my $path_key = $op_info->{$operation};
    my %before;
    
    if ($path_key eq 'path') {
        my $path = $args->{path};
        return undef unless $path;
        my $content = $self->_safe_read_file($path);
        $before{$path} = $content if defined $content;
    } elsif ($path_key eq 'replacements') {
        my $replacements = $args->{replacements};
        return undef unless $replacements && ref($replacements) eq 'ARRAY';
        for my $r (@$replacements) {
            next unless $r->{path};
            next if exists $before{$r->{path}};
            my $content = $self->_safe_read_file($r->{path});
            $before{$r->{path}} = $content if defined $content;
        }
    }
    
    return keys %before ? \%before : undef;
}

sub _capture_patch_files_before {
    my ($self, $args) = @_;
    
    my $patch = $args->{patch} || '';
    my %before;
    
    while ($patch =~ /^\*\*\*\s+(?:Update|Delete)\s+File:\s*(.+)$/gm) {
        my $path = $1;
        $path =~ s/^\s+|\s+$//g;
        next if exists $before{$path};
        my $content = $self->_safe_read_file($path);
        $before{$path} = $content if defined $content;
    }
    
    return keys %before ? \%before : undef;
}

sub _safe_read_file {
    my ($self, $path) = @_;
    return undef unless $path && -f $path;
    my $content = eval {
        open my $fh, '<:encoding(UTF-8)', $path or return undef;
        local $/;
        my $data = <$fh>;
        close $fh;
        $data;
    };
    return $content;
}

=head2 _display_file_diff

Display unified diffs for files changed by a tool operation.

=cut

sub _display_file_diff {
    my ($self, $before_map, $tool_name, $operation, $args, $opts) = @_;
    
    return unless $before_map && ref($before_map) eq 'HASH';
    
    my $skip_opening_hrule = $opts && $opts->{skip_opening_hrule};
    my $has_diffs = 0;
    for my $path (sort keys %$before_map) {
        my $old = $before_map->{$path};
        my $new = $self->_safe_read_file($path);
        next unless defined $new;
        next if (!defined $old && !length($new));
        
        $old //= '';
        
        # Opening hrule before first diff
        if (!$has_diffs) {
            $self->{formatter}->display_hrule() unless $skip_opening_hrule;
            $has_diffs = 1;
        }
        $self->{formatter}->display_diff($old, $new, $path);
    }
    # Closing hrule after all diffs
    $self->{formatter}->display_hrule() if $has_diffs;
}

=head2 _execute_tool

Execute a tool call requested by the AI.

Arguments:
- $tool_call: Hashref with tool call details:
  * id: Tool call ID
  * type: 'function'
  * function: { name, arguments }

Returns:
- JSON string with tool execution result

=cut

sub _execute_tool {
    my ($self, $tool_call) = @_;
    
    # Extract tool_call_id for storage
    my $tool_call_id = $tool_call->{id};
    
    # Use ToolExecutor to execute the tool.
    return $self->{tool_executor}->execute_tool($tool_call, $tool_call_id);
}

=head2 _check_and_handle_interrupt

Combined interrupt check + handle for use at multiple points during iteration.
Checks for any keypress and if detected, adds interrupt message to conversation
and sets the _interrupt_pending flag to short-circuit remaining work.

Arguments:
- $session: Session object
- $messages_ref: Reference to messages array

Returns:
- 1 if interrupt detected and handled
- 0 if no interrupt

=head2 _check_authorization_requests

Check for and process pending authorization requests from child agents.
Delegates to Chat.pm's authorization handler if requests are pending.
Only active for primary sessions that have a broker client and UI.

=cut

sub _check_authorization_requests {
    my ($self) = @_;

    # Only for primary sessions with broker and UI
    return unless $self->{ui};

    # Sub-agents have a UI too but no broker of their own - skip them
    return unless $self->{ui}->can('check_agent_messages');

    my $broker_client = $self->_session_broker_client();
    return unless $broker_client;

    # Quick poll - non-blocking
    eval {
        $self->{ui}->check_agent_messages($broker_client);
    };
    if ($@) {
        log_warning('WorkflowOrchestrator', "Auth relay check failed: $@");
    }
}

=head2 _session_broker_client

Resolve the broker client for this session.

The orchestrator is handed a broker client when it runs as a sub-agent.
The primary session has no broker at startup: the broker is created on
demand when the first sub-agent is spawned, and that client belongs to
the session UI rather than to the agent. Ask the UI for it so the
orchestrator picks it up once it exists.

Returns: The broker client, or undef.

=cut

sub _session_broker_client {
    my ($self) = @_;

    return $self->{broker_client} if $self->{broker_client};

    if ($self->{ui} && $self->{ui}->can('_get_broker_client')) {
        my $client = $self->{ui}->_get_broker_client();
        return $client if $client;
    }

    return undef;
}

=head2 _poll_agent_activity

Render live agent activity during the tool loop so the user can see what
child agents are doing while the manager works. Non-blocking, and a no-op
when there is no UI or no broker.

Returns: Nothing.

=cut

sub _poll_agent_activity {
    my ($self) = @_;

    return unless $self->{ui};
    return unless $self->{ui}->can('poll_agent_activity');

    my $broker_client = $self->_session_broker_client();
    return unless $broker_client;

    eval {
        $self->{ui}->poll_agent_activity($broker_client);
    };
    if ($@) {
        log_debug('WorkflowOrchestrator', "Agent activity poll failed: $@");
    }
}

=head2 _drain_pending_agent_alerts($session, $messages_ref)

Surface the agent / peer messages that are waiting for the manager and
inject the pointer into the conversation as a user message so the next
request carries it.

The idle prompt and the interact prompt wake on the same alerts. This is
the third stop point - the tool loop - where the model would otherwise
keep working without ever hearing about a message that arrived mid-turn.
The pointer is persisted so the history stays paired with the model's
reply.

Arguments:
- $session: Session object (may be undef)
- $messages_ref: Reference to the messages array (modified in place)

Returns: 1 when a pointer was injected, 0 otherwise.

=cut

sub _drain_pending_agent_alerts {
    my ($self, $session, $messages_ref) = @_;

    return 0 unless $self->{ui} && $messages_ref;

    # Collect what arrived while the model was working. With a broker,
    # poll_agent_activity renders activity and records alerts for messages;
    # without one the UI's own poll still reads the bus store.
    $self->_poll_agent_activity();
    if ($self->{ui}->can('poll_agent_events') && !$self->_session_broker_client()) {
        eval { $self->{ui}->poll_agent_events() };
        log_debug('WorkflowOrchestrator', "Agent event poll failed: $@") if $@;
    }

    return 0 unless $self->{ui}->can('drain_pending_agent_alerts');

    my $pointer = eval { $self->{ui}->drain_pending_agent_alerts() };
    if ($@) {
        log_debug('WorkflowOrchestrator', "Agent alert drain failed: $@");
        return 0;
    }
    return 0 unless defined $pointer && length $pointer;

    push @$messages_ref, {
        role    => 'user',
        content => $pointer,
    };

    if ($session && $session->can('add_message')) {
        eval {
            $session->add_message('user', $pointer,
                { collaboration => 'agent_event' });
        };
        log_debug('WorkflowOrchestrator',
            "Persisted agent event pointer to session history") unless $@;
    }

    log_debug('WorkflowOrchestrator',
        "Injected pending agent event pointer into the conversation");
    return 1;
}

=head2 _check_and_handle_interrupt

Check for and handle user interrupt between tool executions.

=cut

sub _check_and_handle_interrupt {
    my ($self, $session, $messages_ref) = @_;
    
    # Skip if we already have a pending interrupt for this iteration
    # (prevents duplicate interrupt message injection)
    return 1 if $self->{_interrupt_pending};
    
    if ($self->_check_for_user_interrupt($session)) {
        $self->_handle_interrupt($session, $messages_ref);
        $self->{_interrupt_pending} = 1;
        
        log_debug('WorkflowOrchestrator', "Interrupt detected mid-iteration, setting pending flag");
        
        return 1;
    }
    
    return 0;
}


=head2 _check_for_user_interrupt

Check for user interrupt (ESC) non-blocking.

Only ESC (char 27) triggers an interrupt. Ctrl+C is intentionally
NOT an interrupt here - it falls through to the global SIGINT handler
in C<clio> which terminates the session cleanly via C<cleanup_handler>.
This matches classic Unix behaviour: Ctrl+C breaks out of the
foreground process, ESC interrupts the in-flight AI response. Other
characters (mouse events, focus events, resize sequences, etc.) are
drained and ignored to prevent false interrupts.

Arguments:
- $session: Session object (to check and set interrupt flag)

Returns:
- 1 if interrupt detected (ESC key pressed)
- 0 if no interrupt

=cut

sub _check_for_user_interrupt {
    my ($self, $session) = @_;

    # Delegate to the shared interrupt helper. The helper centralises the
    # TTY check, the ALRM-state fast path, and the non-blocking read so
    # that the escape-sequence disambiguation can happen in regular code
    # (not a signal handler).
    return CLIO::Core::Interrupt::check(session => $session);
}

=head2 _handle_interrupt

Handle user interrupt by calling interact tool directly (forced).

Instead of injecting a message and hoping the AI calls interact,
we call interact directly. This ensures the user ALWAYS gets prompted
for input when they press ESC, regardless of what the AI was doing.

Arguments:
- $session: Session object
- $messages_ref: Reference to messages array

Returns: Nothing (modifies messages array in place)

=cut

sub _handle_interrupt {
    my ($self, $session, $messages_ref) = @_;

    log_debug('WorkflowOrchestrator', "Handling user interrupt via forced interact");

    # Clear interrupt flag (it's been handled) via the shared helper. This
    # also logs the clear event so we have a single trail of interrupts.
    CLIO::Core::Interrupt::clear(session => $session);
    
    # Stop spinner before showing interact prompt. Use the UI's
    # hide_busy_indicator as the authoritative stop path — it checks
    # the Chat-level spinner (which may have been recreated by
    # show_busy_indicator with a different object). The direct
    # $self->{spinner}->stop() covers the case where the UI delegate
    # is unavailable.
    if ($self->{ui} && $self->{ui}->can('hide_busy_indicator')) {
        $self->{ui}->hide_busy_indicator();
    }
    if ($self->{spinner} && $self->{spinner}->can('stop')) {
        $self->{spinner}->stop();
    }
    
    # Build the interrupt message for the user
    my $interrupt_text = 
        "You pressed ESC to interrupt the agent.\n\n" .
        "What do you need? (new instructions, progress check, approach change, additional info, etc.)";
    
    log_debug('WorkflowOrchestrator', "Calling interact tool directly for user input");
    
    # Get the Interact tool from the registry and call it directly
    my $tool_registry = $self->{tool_registry};
    if ($tool_registry) {
        my $interact_tool = $tool_registry->get_tool('interact');
        if ($interact_tool) {
            # Call interact directly - this is a forced call, not from AI
            my $result = $interact_tool->execute(
                { operation => 'request_input', message => $interrupt_text },
                {
                    session => $session,
                    config => $self->{config},
                    ui => $self->{ui},
                    spinner => $self->{spinner},
                    broker_client => $self->{broker_client},
                }
            );
            
            if ($result && $result->{success} && $result->{output}) {
                # Use metadata.user_response (raw) for the user message
                # content. The output field is wrapped in an attribution
                # envelope for the model-driven tool result; the interrupt
                # path pushes a role='user' message directly so the model
                # sees it as a proper user turn, so the raw text is used.
                my $user_response = $result->{metadata}{user_response}
                    // $result->{output};
                
                # Add user's response as a user message
                push @$messages_ref, {
                    role => 'user',
                    content => $user_response,
                };

                # Persist the steering response to session history. The
                # assistant's ACK is saved by the normal turn-end path, so
                # without this the history ends up with an assistant reply
                # to an instruction that was never stored: the next turn's
                # projection rebuild (or a session resume) drops the
                # steering while keeping the ACK, and the model reverts to
                # its prior plan. collaboration='interrupt' marks it for
                # YaRN so trimming preserves it.
                if ($session && $session->can('add_message')) {
                    $session->add_message('user', $user_response,
                        { collaboration => 'interrupt' });
                    log_debug('WorkflowOrchestrator',
                        "Persisted interrupt steering response to session history");
                }
                
                log_debug('WorkflowOrchestrator', "User responded to interrupt, continuing workflow");
                return;
            } else {
                log_debug('WorkflowOrchestrator', "Interact returned no output or was cancelled");
                # User cancelled or interact failed - add a message that
                # includes the current task context so the model can
                # resume without losing track of what it was doing.
                # Previous behaviour used a bare placeholder
                # "[No response - user cancelled interrupt]" which gave
                # the model no directive and no task reminder. Without
                # the active_task in the dynamic userContext (which
                # happened on first-turn / post-trim sessions), the model
                # had nothing to act on and fell back to the Session Start
                # Protocol in the system prompt — a complete context loss.
                my $task_text = '';
                if ($self->{_current_projection}
                    && length($self->{_current_projection}{active_task} // '')) {
                    $task_text = $self->{_current_projection}{active_task};
                }
                my $msg = "The user pressed ESC to interrupt and then cancelled the prompt.\n\n";
                if (length $task_text) {
                    $msg .= "Continue your work on: $task_text";
                } else {
                    $msg .= "Continue with the current task.";
                }
                push @$messages_ref, {
                    role => 'user',
                    content => $msg,
                };
                # Persist for history pairing coherence: the model's
                # response to this message will be saved, and an unmatched
                # assistant reply degrades the projection on rebuild.
                if ($session && $session->can('add_message')) {
                    $session->add_message('user', $msg,
                        { collaboration => 'interrupt' });
                }
                return;
            }
        } else {
            log_debug('WorkflowOrchestrator', "Interact tool not found in registry");
        }
    } else {
        log_debug('WorkflowOrchestrator', "Tool registry not available for interrupt handling");
    }
    
    # Fallback: if tool registry is not available, inject message and let AI handle it
    # (This preserves the old behavior as a fallback)
    log_debug('WorkflowOrchestrator', "Falling back to message injection for interrupt");
    my $interrupt_message = {
        role => 'user',
        content =>
            "You pressed ESC to interrupt the agent.\n\n" .
            "Use the interact tool to ask what the user needs.\n\n" .
            "The user may want to: give new instructions, check progress, change approach, or provide additional information.",
        metadata => {
            collaboration => 'interrupt',
        },
    };
    push @$messages_ref, $interrupt_message;
}

=head2 _compress_dropped_for_recovery

Creates a compressed summary of dropped messages for context recovery after
reactive trimming due to token limit exceeded errors.

Uses the unified CLIO::Memory::YaRN::compress_for_context_recovery which
extracts previous thread_summary blocks for cross-cycle carryover. The
output is a clean system message containing only the thread_summary block —
no XML tags, no framework narration, no separate topic/todo/git sections
(those are already in the dynamic userContext system message).

Arguments:
- $dropped_messages: Arrayref of message hashes that were dropped
- $last_user_msg:    The most recent user message (for API compatibility;
                     used for placeholder detection and as fallback)
- $session:          Session object (unused — kept for API compatibility)
- $all_messages:     Arrayref of ALL messages before trimming (for
                     previous_summary extraction when the old summary
                     was kept, not dropped)
- $prompt_builder:   Unused — kept for API compatibility
- $raw_user_input:   The raw user input string (NOT the rendered dynamic
                     UC message). Used as original_task for the compressor
                     so the summary's "Current task:" line reflects only
                     what the user actually typed, never the framework-
                     rendered context block.

Returns: Message hashref with role 'system' containing the thread_summary,
         or undef if compression fails or produces empty content.

=cut

sub _compress_dropped_for_recovery {
    my ($dropped_messages, $last_user_msg, $session, $all_messages, $prompt_builder, $context_window, $raw_user_input, $active_todos, $unresolved, $ltm_entries) = @_;

    return undef unless $dropped_messages && @$dropped_messages;

    # Use raw_user_input as the primary original_task. This is the actual
    # user input, NOT the rendered message that includes dynamic UC
    # (compressed_tail, active_todos, context_files, relevant_memory,
    # user_context). Using the rendered content would embed a YaRN summary
    # inside the new summary's "Current task:" line, creating a recursive
    # reference. The compressed_tail is already carried forward via
    # previous_summary extraction; it must NOT also be re-compressed as
    # the "task."
    my $original_task = $raw_user_input // '';

    # If raw_user_input is absent or empty, fall back to the last user
    # message content (for callers/tests that don't set raw_user_input).
    if (!length $original_task && $last_user_msg && ref($last_user_msg) eq 'HASH') {
        $original_task = $last_user_msg->{content} || '';
    }

    # If the original_task is an interrupt placeholder (e.g.
    # "[No response - user cancelled interrupt]" or the new
    # continuation prompt we inject on cancel), scan earlier user
    # messages for the real task. Using the placeholder as
    # original_task causes YaRN to summarise "user cancelled"
    # instead of the actual work, producing a thread_summary that
    # gives the model no actionable context — the same root cause
    # as the context-loss bug.
    if (length $original_task) {
        my $is_placeholder = $original_task =~ /user cancelled interrupt/i
            || $original_task =~ /^The user pressed ESC to interrupt and then cancelled/;
        if ($is_placeholder && $all_messages && ref($all_messages) eq 'ARRAY') {
            for my $msg (reverse @$all_messages) {
                next unless ref($msg) eq 'HASH';
                next unless ($msg->{role} // '') eq 'user';
                my $c = $msg->{content} || '';
                next if $c =~ /user cancelled interrupt/i;
                next if $c =~ /^The user pressed ESC to interrupt and then cancelled/;
                next unless length($c) >= 50;
                $original_task = $c;
                last;
            }
        }
    }

    # If still empty, try to recover the substantive task from the
    # session's durable YaRN thread (never trimmed).
    if (!length $original_task && $session && ref($session)) {
        if ($session->can('id')) {
            my $recovered = eval {
                CLIO::Memory::YaRN::recover_substantive_task($session);
            };
            if (defined $recovered && length $recovered) {
                $original_task = $recovered;
            }
        }
    }

    my $compressed;
    eval {
        # YaRN->new() is cheap (hashref only) and its methods are
        # stateless (operate on passed-in message arrays) — cache per-process.
        state $yarn_cache = CLIO::Memory::YaRN->new();

        # Extract previous_summary from the full message array — the
        # old thread_summary may have been kept (pinned) rather than
        # dropped, so scanning @dropped_messages alone may miss it.
        my $prev = '';
        if ($all_messages && ref($all_messages) eq 'ARRAY') {
            $prev = $yarn_cache->_extract_thread_summary_from_messages($all_messages);
        }

        $compressed = $yarn_cache->compress_for_context_recovery($dropped_messages,
            original_task    => $original_task,
            previous_summary => $prev,
            context_window   => $context_window,
            active_todos     => $active_todos,
            unresolved       => $unresolved,
            ltm_entries      => $ltm_entries,
        );
    };
    if ($@) {
        log_warning('WorkflowOrchestrator', "YaRN compression failed: $@");
    }

    return undef unless $compressed && ref($compressed) eq 'HASH';
    return undef unless defined $compressed->{content} && length($compressed->{content});

    log_debug('WorkflowOrchestrator',
        "Recovery context created: " . length($compressed->{content}) .
        " chars from " . scalar(@$dropped_messages) . " dropped messages");

    # Return a clean system message with the thread_summary content.
    # The content is wrapped in <thread_summary> tags — _role_based_tail_walk
    # and trim_for_token_limit both pin/scan for these tags to preserve
    # cross-cycle carryover.
    return {
        role => 'system',
        content => $compressed->{content},
    };
}

=head2 _summarize_tool_activity (Internal)

Count tool calls by the tool and operation that ran, and collect the file
paths they touched.

Arguments: $tool_calls_made - Arrayref of call records. Each record carries the
canonical tool name in C<name>, the operation in C<operation>, and the raw
JSON argument string in C<arguments>.

Returns: Hashref with C<counts> (label => call count, labels of the form
C<file_operations.read_file>) and C<files> (arrayref of paths, in call order,
deduplicated, capped at 20, most recent first).

=cut

sub _summarize_tool_activity {
    my ($tool_calls_made) = @_;

    require CLIO::Tools::Registry;

    my %counts;
    my @files;

    for my $tc (@{ $tool_calls_made || [] }) {
        my $name = $tc->{name} // $tc->{tool} // 'unknown';
        my $args = $tc->{arguments} // $tc->{args} // {};

        # arguments is the raw JSON string the model emitted, so a hash-only
        # check here never fires and the file list stays empty.
        if (!ref($args) && defined $args && length $args) {
            $args = eval { decode_json($args) } || {};
        }
        $args = {} unless ref($args) eq 'HASH';

        my $owner = CLIO::Tools::Registry->classify_callable(
            $name, $tc->{operation} || $args->{operation});
        my $label = $owner && defined $owner->{operation}
            ? "$owner->{tool}.$owner->{operation}"
            : $name;
        $counts{$label}++;

        # 'file_operations' is not a callable, but a recorded call under that
        # name is still a file operation - failed calls and history predating
        # the per-operation split carry it.
        next unless $name eq 'apply_patch'
            || $name eq 'file_operations'
            || ($owner && $owner->{tool} eq 'file_operations');

        my $path = $args->{path} || '';
        push @files, $path if $path && $path !~ /^\./;
    }

    my %seen;
    @files = grep { !$seen{$_}++ } reverse @files;
    splice(@files, 20) if @files > 20;

    return { counts => \%counts, files => \@files };
}

=head2 _checkpoint_session_progress

Saves a lightweight progress snapshot to the session's own memory
directory under the standard memory key C<session_progress>.
Called periodically during long sessions and before context trim events.
This creates a recovery anchor the agent can retrieve after context is trimmed.

The snapshot is written as a normal key-value file (C<session_progress.json>)
so C<memory_retrieve(key: "session_progress")> and C<memory_list()> reach it
with the same contract as every other session memory entry. A markdown file
beside the store would be invisible to both.

Arguments:
- $session: Session object
- $tool_calls_made: Arrayref of tool calls executed so far
- $iteration: Current iteration number
- $messages: Arrayref of current message history (for conversation topic)

=cut

sub _checkpoint_session_progress {
    my ($self, $session, $tool_calls_made, $iteration, $messages) = @_;

    eval {
        # The snapshot describes one session's progress. Two sessions in the
        # same project would overwrite each other's checkpoint if it lived in
        # the project directory, so it is written beside the session it
        # belongs to. No session id means no checkpoint: a CWD-relative
        # fallback would write the snapshot somewhere nobody reads.
        my $session_id = (ref($session) && $session->can('id')) ? $session->id : undef;
        unless (defined $session_id && length $session_id) {
            log_debug('WorkflowOrchestrator', 'Session progress checkpoint skipped: session has no id');
            return;
        }

        require CLIO::Util::PathResolver;
        my $memory_dir = eval { CLIO::Util::PathResolver::get_session_memory_dir($session_id) };
        my $dir_error = $@;
        unless (defined $memory_dir && length $memory_dir) {
            log_debug('WorkflowOrchestrator', "Session progress checkpoint skipped: $dir_error");
            return;
        }

        my @parts = ();
        push @parts, "# Session Progress Checkpoint";
        push @parts, "Updated: " . localtime();
        push @parts, "Iteration: $iteration";
        push @parts, "";

        # Summarize tool calls made
        if ($tool_calls_made && @$tool_calls_made) {
            my $activity = _summarize_tool_activity($tool_calls_made);
            my $counts = $activity->{counts};
            my @recent_files = @{ $activity->{files} };

            push @parts, "## Tool Activity";
            push @parts, "Total tool calls: " . scalar(@$tool_calls_made);
            for my $t (sort { $counts->{$b} <=> $counts->{$a} } keys %$counts) {
                push @parts, "- $t: $counts->{$t} calls";
            }
            push @parts, "";

            # Recent files touched (deduplicated and capped by the helper)
            if (@recent_files) {
                push @parts, "## Files Touched";
                push @parts, "- $_" for @recent_files;
                push @parts, "";
            }
        }

        # Include todo state inline (no helper indirection).
        if ($session && ref($session) && $session->can('state')) {
            my $session_state = $session->state();
            my $todos = $session_state->{session_goals} || [];
            if ($todos && ref($todos) eq 'ARRAY' && @$todos) {
                push @parts, "## Task State";
                for my $todo (@$todos) {
                    next unless ref($todo) eq 'HASH';
                    my $status = $todo->{status} // 'pending';
                    my $title  = $todo->{title}  // 'Untitled';
                    push @parts, "- [$status] $title";
                }
                push @parts, "";
            }
        }

        # Git state and conversation topic are surfaced via the
        # dynamic userContext system message (which survives
        # trimming). The checkpoint file is for out-of-band
        # inspection only.

        my $content = join("\n", @parts);

        require File::Path;
        File::Path::make_path($memory_dir, { mode => 0700 }) unless -d $memory_dir;
        atomic_write(
            "$memory_dir/session_progress.json",
            encode_json({
                key       => 'session_progress',
                content   => $content,
                timestamp => time(),
            }),
            encoding => 'UTF-8',
        );

        log_debug('WorkflowOrchestrator', "Session progress checkpoint saved (iteration $iteration, " . length($content) . " chars)");
    };
    if ($@) {
        log_debug('WorkflowOrchestrator', "Failed to checkpoint session progress: $@");
    }
}

=head2 _render_context_files_for_user_context

Render session's context_files (added via /context add) as a block
suitable for inclusion in the prose-rendered history. The block is
appended after # Environment via get_user_context()
context_files_block projection field.

Returns empty string if no files are configured or none are readable.

The format mirrors the legacy inject_context_files() block:
  [CONTEXT FILES]
  The following files were added to context by the user.
  Reference these files when relevant to the conversation.
  Total estimated tokens: ~N
  <context_file path="..." tokens="~N">...</context_file>

Arguments:
- $session: Session object (used to access $session->{context_files},
            which is the live storage used by the /context add command)

Returns: String, or empty string if no files

=cut

sub _render_context_files_for_user_context {
    my ($self, $session) = @_;

    # Read from $session->{context_files} directly - this is the same
    # storage the /context add command writes to. Reading from
    # $session->state()->{context_files} (the old location) returned an
    # always-empty array, silently dropping every /context add file
    # from the dynamic userContext.
    return '' unless $session;
    return '' unless $session->{context_files} && ref($session->{context_files}) eq 'ARRAY';
    my @files = @{$session->{context_files}};
    return '' unless @files;

    my $context_content = '';
    my $total_tokens = 0;
    my $loaded = 0;

    for my $file (@files) {
        next unless -f $file;
        my $content;
        eval {
            open my $fh, '<:encoding(UTF-8)', $file or die "Cannot read: $!";
            local $/;
            $content = <$fh>;
            close $fh;
        };
        next if $@ || !defined $content;

        # Strip control chars that would corrupt the XML structure.
        $content =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]//g;

        my $tokens = int(length($content) / 4);
        $total_tokens += $tokens;

        $context_content .= "\n<context_file path=\"$file\" tokens=\"~$tokens\">\n";
        $context_content .= $content;
        $context_content .= "\n</context_file>\n";
        $loaded++;
    }

    return '' unless $loaded;

    return "[CONTEXT FILES]\n"
        . "The following files were added to context by the user.\n"
        . "Reference these files when relevant to the conversation.\n"
        . "Total estimated tokens: ~$total_tokens\n"
        . $context_content;
}

=head2 _record_turn_metrics($api_response, $session)

Record performance metrics from an API response into session state.
Tracks per-iteration TTFT, TPS, tokens, and duration. Maintains
running averages and stores the last iteration's metrics for /stats.

=cut

sub _record_turn_metrics {
    my ($self, $api_response, $session) = @_;
    return unless $api_response && $session;

    my $metrics = $api_response->{metrics} || {};
    my $usage = $api_response->{usage} || {};

    # Extract what we have
    my $ttft = $metrics->{ttft};
    my $tps = $metrics->{tps};
    my $duration = $metrics->{duration};
    my $output_tokens = $metrics->{tokens} || $usage->{completion_tokens} || 0;
    my $input_tokens = $usage->{prompt_tokens} || 0;
    my $tool_calls_count = $api_response->{tool_calls} ? scalar(@{$api_response->{tool_calls}}) : 0;

    # Get or initialize session performance state
    my $state = $session->can('state') ? $session->state() : undef;
    return unless $state;

    $state->{perf} ||= {
        total_turns     => 0,
        total_duration  => 0,
        total_tokens_in => 0,
        total_tokens_out => 0,
        total_ttft      => 0,
        ttft_count      => 0,   # Only count turns that had TTFT data
        total_tps       => 0,
        tps_count       => 0,   # Only count turns that had TPS data
    };

    my $perf = $state->{perf};

    # Update totals
    $perf->{total_turns}++;
    $perf->{total_duration} += ($duration || 0);
    $perf->{total_tokens_in} += $input_tokens;
    $perf->{total_tokens_out} += $output_tokens;

    if (defined $ttft && $ttft > 0) {
        $perf->{total_ttft} += $ttft;
        $perf->{ttft_count}++;
    }

    if (defined $tps && $tps > 0) {
        $perf->{total_tps} += $tps;
        $perf->{tps_count}++;
    }

    # Store last iteration metrics (overwritten each turn)
    $perf->{last} = {
        ttft         => $ttft,
        tps          => $tps,
        duration     => $duration,
        tokens_in    => $input_tokens,
        tokens_out   => $output_tokens,
        tool_calls   => $tool_calls_count,
        timestamp    => time(),
    };

    log_debug('WorkflowOrchestrator', sprintf(
        "Turn metrics: TTFT=%.2fs TPS=%.1f tokens_in=%d tokens_out=%d duration=%.1fs tools=%d",
        $ttft // 0, $tps // 0, $input_tokens, $output_tokens, $duration // 0, $tool_calls_count
    ));
}

=head2 _record_context_stats($session, $api_response)

Record the context budget and composition for one API request.

Sources, each from the code that produced it:
- APIManager::get_last_context_plan: context window, prompt budget, tool
  tokens, effective limit, trim target, estimate before/after, whether
  the proactive trim fired, and what it dropped.
- APIManager plan's breakdown: tokens by role and by field (content,
  tool_calls, reasoning).
- The projection's stats: how many turns/messages it kept, and how much
  it archived into the compressed tail.
- The provider's usage: the prompt and completion counts it reported,
  including cache hits when the provider reports them.

Arguments:
- $session: Session object (must expose state())
- $api_response: HashRef from the API call

Returns: nothing

=cut

sub _record_context_stats {
    my ($self, $session, $api_response) = @_;
    # Session may be a plain hashref in tests and in some embedded callers.
    require Scalar::Util;
    return unless Scalar::Util::blessed($session) && $session->can('state');

    my $state = $session->state();
    return unless Scalar::Util::blessed($state) && $state->can('record_context_stats');

    my $plan = ($self->{api_manager} && $self->{api_manager}->can('get_last_context_plan'))
        ? $self->{api_manager}->get_last_context_plan()
        : {};
    return unless $plan && ref($plan) eq 'HASH' && %$plan;

    my $usage = (ref($api_response->{usage}) eq 'HASH') ? $api_response->{usage} : {};
    my $projection = $self->{_current_projection};
    my $proj_stats = (ref($projection) eq 'HASH' && ref($projection->{stats}) eq 'HASH')
        ? $projection->{stats} : {};

    my $entry = {
        timestamp            => time(),
        model                => $plan->{model} // '',
        provider             => ($self->{api_manager} ? $self->{api_manager}->get_current_provider() : ''),
        budget               => $plan,
        projection           => $proj_stats,
        usage_prompt_tokens  => $usage->{prompt_tokens} // 0,
        usage_completion_tokens => $usage->{completion_tokens} // 0,
        usage_cached_tokens  => $usage->{cached_tokens} // 0,
    };

    # The orchestrator trims before every API call as well. When that trim
    # fired, record it; the APIManager plan then describes the array that
    # was actually serialized.
    if ($self->{_pre_api_trim_plan}) {
        my $pre = $self->{_pre_api_trim_plan};
        $entry->{pre_api_trim} = {
            dropped_messages         => $pre->{dropped_messages} // 0,
            dropped_estimated_tokens => $pre->{dropped_estimated_tokens} // 0,
            thread_summary_chars     => $pre->{thread_summary_chars} // 0,
            messages_before          => $pre->{messages_before} // 0,
            messages_after           => $pre->{messages_after} // 0,
        };
    }

    $state->record_context_stats($entry);
    return;
}


=head2 get_performance_summary

Get a summary of session performance metrics for /stats display.

Returns: Hashref with averages, totals, and last iteration data.

=cut

sub get_performance_summary {
    my ($self) = @_;

    my $session = $self->{session};
    return undef unless $session && $session->can('state');

    my $state = $session->state();
    my $perf = $state->{perf};
    return undef unless $perf && $perf->{total_turns};

    return {
        # Averages
        avg_ttft     => $perf->{ttft_count} > 0 ? ($perf->{total_ttft} / $perf->{ttft_count}) : undef,
        avg_tps      => $perf->{tps_count} > 0 ? ($perf->{total_tps} / $perf->{tps_count}) : undef,
        avg_duration => $perf->{total_turns} > 0 ? ($perf->{total_duration} / $perf->{total_turns}) : undef,

        # Totals
        total_turns      => $perf->{total_turns},
        total_duration   => $perf->{total_duration},
        total_tokens_in  => $perf->{total_tokens_in},
        total_tokens_out => $perf->{total_tokens_out},
        total_tokens     => $perf->{total_tokens_in} + $perf->{total_tokens_out},

        # Last iteration
        last => $perf->{last},
    };
}

# =============================================================================
# DIAGNOSTIC: Token limit exceeded state dump
sub _extract_session_marker {
    my ($self, $content, $session) = @_;
    
    # Try structured format first: <!--session:{"title":"name here"}-->
    if ($content =~ s/[ \t]*<!--session:\{[^}]*"title"[ \t]*:[ \t]*"([^"]{3,80})"[^}]*\}-->[ \t]*//s) {
        my $title = $1;
        $title =~ s/^\s+|\s+$//g;
        if (length($title) >= 3) {
            $session->session_name($title);
            log_debug('WorkflowOrchestrator', "Session named by AI: $title");
        }
        return ($content, 1);
    }
    
    # Try simple format: <!--session:simple-name-->
    # Character class allows '.' for date-version tags (e.g.
    # "doc-sync-20260904.1"); see CLIO::Util::TextSanitizer for the
    # matching strip regex used elsewhere.
    if ($content =~ s/[ \t]*<!--session:([a-z][a-z0-9._-]{2,50})-->[ \t]*//si) {
        my $title = $1;
        $title =~ s/^\s+|\s+$//g;
        if (length($title) >= 3) {
            $session->session_name($title);
            log_debug('WorkflowOrchestrator', "Session named by AI: $title");
        }
        return ($content, 1);
    }
    
    return ($content, 0);
}

=head2 _read_ltm_entries_for_projection

Read the session's LTM (if any) and return the flat list of
{confidence, content, type} hashes suitable for ContextBuilder's
relevance scoring. Returns [] when the session has no LTM or the
LTM has no entries.

=cut

sub _read_ltm_entries_for_projection {
    my ($self, $session) = @_;
    return [] unless $session && $session->can('ltm');
    my $ltm = eval { $session->ltm() };
    return [] unless $ltm && $ltm->can('get_entries_for_projection');
    return eval { $ltm->get_entries_for_projection() } || [];
}

=head2 _active_task_text

Return the active task text for the projection. Derives the task from the
live conversation rather than session goals: session goals can become stale
when the user pivots mid-session, and a stale active_task leaks into the
compressed_tail as "Current task:" -- causing the model to reset to outdated
work (the bug fixed in d3ef9ee4).

Resolution order:
1. The current user_input, but only when it is substantive (>= 50 chars,
   matching YaRN::find_substantive_task). A short acknowledgement is NOT a
   task and must not overwrite the real one. This covers the first turn of
   a session, where history is empty (user input is saved after
   _build_turn_context).
2. The most recent substantive (>= 50 char) user message from the session's
   full conversation history (YaRN::find_substantive_task, newest-first).
3. The durable YaRN thread (recover_substantive_task), which is never
   trimmed -- so the original task is recoverable even after aggressive
   context trimming removed it from the in-memory history.
4. '' when nothing substantive is available.

=cut

sub _active_task_text {
    my ($self, $session, $user_input) = @_;
    return '' unless $session;

    # Session goals are no longer used as the primary active_task source.
    # They can become stale when the user pivots mid-session (e.g.
    # approving a different approach), and a stale active_task leaks
    # into the compressed_tail as "Current task:" — causing the model
    # to reset to outdated work. Instead, derive the task from the
    # live conversation.

    # Primary: current user input, but only when it is substantive. Short
    # acknowledgements ("yes", "proceed", "ship it") are not tasks and must
    # not overwrite the substantive task recovered from history below --
    # otherwise the compressed summary's "Current task:" line collapses to a
    # one-word ack, losing the real task context. The 50-char floor matches
    # YaRN::find_substantive_task's substantiveness threshold so the two
    # sources agree on what counts as a task. This is still critical for the
    # first turn of a session, where history is empty (the user input has not
    # been saved yet -- State::add_message runs after _build_turn_context):
    # a real first-turn request is usually well over 50 chars.
    if (defined $user_input && length($user_input // '') >= 50) {
        return $user_input;
    }

    # Fallback 2: ask YaRN for the substantive task from the session's
    # full history. YaRN::find_substantive_task scans newest-first
    # (>=50 chars), so when no goals are set, the most recent
    # substantive user message wins - same precedence rule as above.
    return '' unless $session->can('get_conversation_history');
    my $history = eval { $session->get_conversation_history() };
    my $candidate = $user_input // '';
    my $task = CLIO::Memory::YaRN::find_substantive_task($candidate, $history);

    # Fallback 3: recover from the durable YaRN thread. The session's
    # conversation history is stored in full; the projection (ContextBuilder)
    # selects recent turns and compresses the rest into compressed_tail,
    # which may have dropped the original user task message. The YaRN thread is
    # never trimmed, so recover_substantive_task can always find the
    # original task even after aggressive context trimming.
    if (!length($task) && $session->can('id')) {
        $task = CLIO::Memory::YaRN::recover_substantive_task($session);
    }

    # Enforce the substantive floor: active_task is either a substantive
    # (>= 50 char) task or ''. find_substantive_task's candidate fallback
    # (and, rarely, the ack itself when no substantive history exists) can
    # return a short acknowledgement like "yes" or "proceed"; seeding the
    # compressed summary's "Current task:" line with that collapses the task
    # context. A short string is not a task, so drop it. (The user's live
    # message is still present in the conversation; this only affects the
    # task label the projection seeds.)
    if (length($task) < 50) {
        $task = '';
    }

    return $task;
}

=head2 _read_active_todos_for_projection

Read the todo list and return it in the shape ContextBuilder expects
(arrayref of {id, status, content}). Returns [] when no session or no
todos.

Completed items are returned too, not filtered out. They are the only
durable record of what is already finished; an agent that has lost its
context will otherwise pick up work whose todo was marked complete half
an hour ago and do it again. They sort after the active items and are
capped at five, so the renderer's total cap always drops completed
entries before active ones.

TodoStore stores items as {title, description, status, ...} (see
CLIO::Session::TodoStore's POD). Earlier this function read
$todo->{content} (which doesn't exist on TodoStore records) and so
returned blank content for every todo - the model's "Active todos"
section rendered as `- [in-progress]` with no title or description.
Fixed: prefer `title` (with `description` appended when present) and
fall back to `content` for backwards compatibility with any
non-TodoStore data sources.

Also: TodoStore's constructor takes `sessions_dir`, NOT `clio_dir`.
Using `find_clio_dir` + `/sessions` produced `<project>/sessions`
instead of `<project>/.clio/sessions` — the session JSON files live
in `.clio/sessions/` (saved via PathResolver::get_sessions_dir), so
todos written to `./sessions/` were orphaned and never loaded on
resume. Fixed: use PathResolver::get_sessions_dir() for consistency
with State.pm's session-file resolution.

=cut

sub _read_active_todos_for_projection {
    my ($self, $session) = @_;
    return [] unless $session;

    eval {
        require CLIO::Session::TodoStore;
        require CLIO::Util::PathResolver;
    };
    return [] if $@;

    my $sessions_dir = eval { CLIO::Util::PathResolver::get_sessions_dir() };
    return [] if $@;

    my $store = CLIO::Session::TodoStore->new(
        sessions_dir => $sessions_dir,
        session_id   => $session->can('id') ? $session->id() : undef,
    );
    my $todos = eval { $store->read() };
    return [] unless $todos && ref($todos) eq 'ARRAY';

    # Completed items are included, not filtered out. They are the only
    # durable record of what is finished, and an agent that has lost its
    # context will otherwise restart work whose todo was already marked
    # complete. The renderer caps the total, so they cannot crowd out the
    # active list - they sort last, which makes the cap drop them first.
    my $MAX_COMPLETED = 5;
    my (@active, @completed);
    for my $todo (@$todos) {
        next unless ref($todo) eq 'HASH';
        my $status = $todo->{status} // 'not-started';
        # TodoStore normalizes 'pending' to 'not-started' on write;
        # accept both spellings for forward compatibility.
        next unless grep { $status eq $_ }
            ('in-progress', 'pending', 'not-started', 'blocked', 'completed');
        # Resolve content: TodoStore uses title + description. Some
        # legacy code paths may have stored under `content`, so honor
        # that too.
        my $content = $todo->{title} || $todo->{content} || '';
        if ($todo->{description} && length $todo->{description}) {
            $content .= ': ' . $todo->{description} if length $content;
            $content .= $todo->{description} unless length $content;
        }
        my $entry = {
            id      => $todo->{id},
            status  => $status,
            content => $content,
        };
        if ($status eq 'completed') {
            push @completed, $entry;
        } else {
            push @active, $entry;
        }
    }

    # Most recently completed first: the last thing finished is the best
    # evidence of where the work stands.
    @completed = sort { ($b->{id} // 0) <=> ($a->{id} // 0) } @completed;
    @completed = @completed[0 .. $MAX_COMPLETED - 1]
        if @completed > $MAX_COMPLETED;

    return [ @active, @completed ];
}

=head2 _collect_unresolved_state

Walk the recent history and collect strings describing unresolved
state: failed tool results (containing "ERROR", "FAILED", or
"undefined"), blocked todos, and recent [SYSTEM: ...] nudges. Used
by ContextBuilder for LTM relevance scoring.

Arguments:
- $history: ArrayRef of message hashes from session history.
- $session: Session object (required for blocked-todo surfacing).
  The previous version read $self->{_session}, which is never set
  anywhere in WorkflowOrchestrator, so the blocked-todo surfacing
  path was silently dead code. Pass $session explicitly so this
  method actually sees the session's TodoStore.

Returns arrayref of strings, capped at 10 to keep the keyword overlap
scoring bounded.

=cut

sub _collect_unresolved_state {
    my ($self, $history, $session) = @_;
    return [] unless $history && ref($history) eq 'ARRAY';

    # LongTerm->new() is cheap (hashref only), but sanitize_narration
    # is stateless (uses package-level @SANITIZE_DROP_PHRASES). Cache the
    # instance on $self to avoid redundant construction every turn.
    $self->{_sanitizer} //= do {
        require CLIO::Memory::LongTerm;
        CLIO::Memory::LongTerm->new();
    };
    my $sanitizer = $self->{_sanitizer};

    # Read blocked todos from TodoStore and surface them as
    # unresolved state. The user explicitly marked the todo as
    # blocked - that's a signal the model needs to see when
    # LTM relevance scoring runs, so framework-related memories
    # (like "model-facing prompt paths must NEVER tell the
    # model about framework-internal events") get the category
    # boost and surface to help the model recover from the
    # blocked state.
    #
    # Skipped if TodoStore is unreachable (e.g. test environments
    # without a session dir). The eval guards the load.

    my @unresolved;
    eval {
        require CLIO::Session::TodoStore;
        require CLIO::Util::PathResolver;
        my $sessions_dir = CLIO::Util::PathResolver::get_sessions_dir();
        my $store = CLIO::Session::TodoStore->new(
            sessions_dir => $sessions_dir,
            session_id   => $session && $session->can('id') ? $session->id() : undef,
        );
        my $todos = $store->read();
        if ($todos && ref($todos) eq 'ARRAY') {
            for my $todo (@$todos) {
                next unless ref($todo) eq 'HASH';
                next unless ($todo->{status} // '') eq 'blocked';
                my $content = $todo->{title} || $todo->{content} || '';
                next unless length $content;
                # Include description and blockedReason when present so
                # LTM relevance scoring has more signal to match against
                # (the "blocked todo: <title>" line is short and unlikely to
                # score above the relevance floor for framework-meta
                # memories).
                if (length $todo->{description} // '') {
                    $content .= ' - ' . $todo->{description};
                }
                if (length $todo->{blockedReason} // '') {
                    $content .= ' (reason: ' . $todo->{blockedReason} . ')';
                }
                push @unresolved, "blocked todo: $content";
                last if @unresolved >= 10;
            }
        }
    };
    log_debug('WorkflowOrchestrator', "TodoStore load for blocked todos: $@") if $@;

    my $n = scalar(@$history);
    my $start = $n - 30;
    $start = 0 if $start < 0;
    for my $i ($start .. $n - 1) {
        my $msg = $history->[$i];
        next unless ref($msg) eq 'HASH';
        my $role = $msg->{role} // '';
        my $content = $msg->{content} // '';

        if ($role eq 'tool') {
            # A result the tool layer recorded as successful is not
            # unresolved state, whatever words its output happens to
            # contain: a passing test summary says "Failed: 0".
            next if !$msg->{is_error} && $content =~ /\[exit:0\b/;
            # Reports, previews, and persisted-result markers are
            # bookkeeping, not failures.
            next if _is_report_output($content);
        }

        if ($role eq 'tool' && $content =~ /\b(ERROR|FAILED|FATAL|UNDEFINED|Exception|croak|Died at|stack trace|traceback|status:\s*failed|HTTP\/\S+\s+5\d\d|connection refused|timeout|out of memory)\b/i) {
            # Tool error: include the error text directly. The prose
            # renderer's "- " bullet already structures the list; a
            # "tool_error:" prefix would be framework-mechanic
            # narration that the model treats as instruction.
            # Sanitize so any internal tool names / LTM references
            # in the error message get cleaned.
            my $line = $sanitizer->sanitize_narration(_first_meaningful_line($content, 200));
            push @unresolved, $line if length $line;
        }
        # [SYSTEM: ...] user nudges are framework narration. Per the
        # LTM pattern "model-facing prompt paths must NEVER tell the
        # model about framework-internal events" we deliberately do
        # not surface them as unresolved state. The model should
        # never see them at all - if one leaked into the history it
        # belongs in the sanitizer, not in the unresolved list.
        last if @unresolved >= 10;
    }
    return \@unresolved;
}

=head2 _is_report_output

Return true for tool output that is a report or a bookkeeping marker rather
than a failure.

A summary of a test run, a paginated tool-result marker, or a serialized
result blob all read as narrative about the system. Pulling one into the
unresolved-state list puts a passing run or a preview header in front of
the model as a "current blocker".

=cut

sub _is_report_output {
    my ($content) = @_;
    return 0 unless defined $content && length $content;

    # Persisted-result previews and chunk markers.
    return 1 if $content =~ /\[TOOL_RESULT_(?:PREVIEW|STORED)\b/;
    return 1 if $content =~ /\[CONTENT WARNINGS\]/;

    # A test-run summary. Its "Failed: 0" line is what the failure keyword
    # search used to trip over.
    return 1 if $content =~ /^=+\s*$/m && $content =~ /^\s*Total tests:\s*\d+/m;
    return 1 if $content =~ /^\s*(?:Passed|Failed|Hung|Skipped):\s*\d+\s*$/m;

    # A serialized tool result (apply_patch, commit metadata, ...) rather
    # than prose output.
    return 1 if $content =~ /\A\s*\{/ && $content =~ /"(?:results|staged_files|files_created|success)"\s*:/;

    return 0;
}

=head2 _first_meaningful_line

Return the first line of a tool result that carries content, truncated to
$max characters. Tool output frequently opens with blank lines or a
separator rule; taking a fixed-width prefix of the raw text instead yields
those, and the model reads a line of dashes as a blocker.

=cut

sub _first_meaningful_line {
    my ($content, $max) = @_;
    return '' unless defined $content && length $content;
    $max = 200 unless defined $max && $max > 0;

    for my $line (split /\n/, $content) {
        $line =~ s/\s+\z//;
        next unless $line =~ /\S/;
        # Skip separator rules and box-drawing lines.
        next if $line =~ /\A[\s=\-*_#~^+<>|]{3,}\z/;
        return substr($line, 0, $max);
    }
    return '';
}

1;

__END__

=head1 WORKFLOW DIAGRAM

The orchestrator implements this flow:

    User Input
        ↓
    Build Messages (system + history + user)
        ↓
    ┌─────────────────────────────────┐
    │  Iteration Loop                 │
    │  (max 10 iterations)            │
    │                                 │
    │  1. Send to AI with tools       │
    │     ↓                           │
    │  2. Check response              │
    │     ↓                           │
    │  3. Has tool_calls?             │
    │     ├─ YES → Execute tools      │
    │     │        Add results        │
    │     │        Continue loop      │
    │     │                           │
    │     └─ NO → Return response    │
    │              (DONE)             │
    └─────────────────────────────────┘
        ↓
    Return to user

=head1 ARCHITECTURE

WorkflowOrchestrator is the NEW main entry point for AI interactions.

OLD (Pattern Matching):
    User → SimpleAIAgent → Regex Detection → Protocol Execution → Response

NEW (Tool Calling):
    User → WorkflowOrchestrator → AI with Tools → Tool Execution → AI → Response

The orchestrator:
- AI-directed tool decisions
- Enables multi-turn tool use (tool → tool → answer)
- Scales to any number of tools
- Follows industry standard (OpenAI format)

=head1 INTEGRATION

See L<CLIO::Tools::Registry> for tool registration,
L<CLIO::Core::APIManager> for API communication,
and L<CLIO::Core::ToolExecutor> for tool execution.

=head1 LICENSE

GPL-3.0-only

=cut
