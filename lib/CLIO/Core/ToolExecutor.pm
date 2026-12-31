# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::ToolExecutor;

use strict;
use warnings;
use utf8;
use Encode qw(decode);
use CLIO::Core::Logger qw(should_log log_debug log_warning);
use CLIO::Core::ErrorContext qw(classify_error format_error);
use CLIO::Util::JSONRepair qw(repair_malformed_json);
use CLIO::Util::JSON qw(encode_json decode_json safe_decode_json safe_encode_json);
use CLIO::Session::ToolResultStore;
use CLIO::Logging::ToolLogger;
use CLIO::Security::SecretRedactor qw(DEFAULT_REDACT_LEVEL redact redact_any redact_known_secrets);
use Storable qw(dclone);
use Time::HiRes qw(time);

=encoding UTF-8

=head1 NAME

CLIO::Core::ToolExecutor - Bridge between AI tool calls and protocol handlers

=head1 DESCRIPTION

Maps OpenAI-format tool calls to CLIO protocol handlers.
This is the execution layer that connects the WorkflowOrchestrator
to the actual protocol implementations.

Handles large tool results via ResultStorage:
- Results <8KB: returned inline
- Results >8KB: saved to disk, preview + marker returned
- AI uses read_tool_result to fetch chunks

Tool Format (from AI):
    {
        "id": "call_abc123",
        "type": "function",
        "function": {
            "name": "file_operations",
            "arguments": "{\"operation\":\"read\",\"path\":\"README.md\"}"
        }
    }

Protocol Format (for handlers):
    [FILE_OP:read:path=<base64_path>]
    [GIT:action=status:params=<base64_params>]
    [URL_FETCH:action=fetch:params=<base64_url>]

=head1 SYNOPSIS

    use CLIO::Core::ToolExecutor;
    
    my $executor = CLIO::Core::ToolExecutor->new(
        session => $session,
        debug => 1
    );
    
    my $result = $executor->execute_tool($tool_call, $tool_call_id);

=cut

sub new {
    my ($class, %args) = @_;
    
    my $self = {
        session => $args{session},
        tool_registry => $args{tool_registry},
        config => $args{config},  # Store config for API keys (web search, etc.)
        ui => $args{ui},  # Store UI for tools
        spinner => $args{spinner},  # Store spinner for interactive tools
        broker_client => $args{broker_client},  # Broker client for multi-agent coordination
        api_manager => $args{api_manager},  # API manager for current model info
        debug => $args{debug} || 0,
        orchestrator => $args{orchestrator},  # Orchestrator for cache invalidation
        storage => CLIO::Session::ToolResultStore->new(debug => $args{debug}),
    };
    
    bless $self, $class;
    
    # Initialize ToolLogger
    if ($args{session} && $args{session}->{session_id}) {
        $self->{tool_logger} = CLIO::Logging::ToolLogger->new(
            session_id => $args{session}->{session_id},
            debug => $args{debug},
            persist => $args{no_log} ? 0 : 1,  # --no-log / --incognito
        );
        log_debug('ToolExecutor', "Initialized ToolLogger")
            unless $args{no_log};
    }
    
    # Debug: Log if UI is available
    if (should_log('DEBUG')) {
        if ($self->{ui}) {
            log_debug('ToolExecutor', "UI available for tools");
        } else {
            log_debug('ToolExecutor', "WARNING: UI is undefined - tools won't have collaboration access");
        }
    }
    
    log_debug('ToolExecutor', "Initialized with ToolResultStore");
    
    return $self;
}

=head2 execute_tool

Execute a tool call from the AI.

Arguments:
- $tool_call: Hashref with tool call details:
  * id: Tool call ID
  * type: 'function'
  * function: { name, arguments }
- $tool_call_id: The tool call ID (for storage)

Returns:
- JSON string with execution result

=cut

sub execute_tool {
    my ($self, $tool_call, $tool_call_id) = @_;
    
    my $start_time = time();  # Start timing
    
    # Validate tool call structure
    unless ($tool_call && ref($tool_call) eq 'HASH') {
        return $self->_error_result("Invalid tool call structure");
    }
    
    my $tool_name = $tool_call->{function}->{name};
    my $arguments_json = $tool_call->{function}->{arguments};

    # Phase 3 records the name the model actually emitted before rewriting
    # an alias to its canonical tool. Use that name for the surface check;
    # a direct caller has no marker and the function name is the emitted one.
    my $declared_name = $tool_call->{_emitted_name} // $tool_name;
    
    # Defensive: some servers (e.g., llama.cpp) send arguments as a parsed
    # JSON object instead of a string.  Re-encode to a string if needed.
    if (ref($arguments_json)) {
        log_debug('ToolExecutor',
            "Tool '$tool_name' arguments is " . ref($arguments_json) . " - re-encoding to JSON string");
        $arguments_json = safe_encode_json($arguments_json, '{}');
        $tool_call->{function}->{arguments} = $arguments_json;
    }
    
    unless ($tool_name && defined $arguments_json) {
        return $self->_error_result("Missing tool name or arguments");
    }
    
    log_debug('ToolExecutor', "Executing tool: $tool_name (id=$tool_call_id)");
    
    # Parse arguments with UTF-8 handling
    # Reuse pre-parsed args from WorkflowOrchestrator when available
    my $arguments;
    if ($tool_call->{_parsed_args}) {
        $arguments = $tool_call->{_parsed_args};
    } else {
    eval {
        # Repair malformed JSON from AI (e.g., "offset":, → "offset":null,)
        my $json_str = repair_malformed_json($arguments_json, should_log('DEBUG'));
        
        # decode_json expects BYTES (not Perl's internal UTF-8 character strings)
        # If the string is UTF-8 flagged (wide characters), encode it to bytes first
        if (utf8::is_utf8($json_str)) {
            # String has UTF-8 flag - encode to bytes
            utf8::encode($json_str);
        }
        $arguments = decode_json($json_str);
    };
    }
    if (!$arguments && $@) {
        my $error = $@;
        log_debug('ToolExecutor', "JSON parse error: $error");
        
        # Log the error
        $self->_log_tool_operation({
            tool_call_id => $tool_call_id,
            tool_name => $tool_name,
            operation => 'parse_error',
            parameters => { raw_json => $arguments_json },
            output => {},
            action_description => "Failed to parse arguments",
            sent_to_ai => "ERROR: Failed to parse tool arguments: $error",
            success => 0,
            error => "JSON parse error: $error",
            execution_time_ms => int((time() - $start_time) * 1000)
        });
        
        return $self->_error_result("Failed to parse tool arguments: $error");
    }
    
    # PHASE 1: Normalize dual JSON parameters (_json variants)
    # If agent passed content_json (object), convert to content (string)
    # This allows agents to pass complex data without escaping
    $arguments = $self->_normalize_dual_json_params($arguments);
    
    # PHASE 2: Handle oneOf parameters (standard JSON Schema)
    # If tool uses oneOf with string/object types, accept both formats
    # This uses standard JSON Schema instead of custom "json_string" type
    $arguments = $self->_normalize_oneof_params($arguments, $tool_name);
    
    # Get tool from registry
    my $tool_registry = $self->{tool_registry};
    unless ($tool_registry) {
        return $self->_error_result("Tool registry not available");
    }

    # Strict surface check. The registry publishes a fixed set of callable
    # names; a name outside that set was never sent to the model. Accepting it
    # (as the canonical tool name or a hidden alias) lets a model call
    # something it was never given and still reach a real operation, which is
    # how "file_operations" and "delete" silently became file reads and memory
    # deletes. MCP and plugin tools are appended to the API definitions by
    # WorkflowOrchestrator and carry their own prefixes.
    # A grouping name plus an operation is NOT accepted here. The text format
    # that produces it ("[file_operations read_file]") is normalized by
    # ToolCallExtractor, which knows it is reading text; by the time a call
    # reaches this point the name must already be callable. Anything else is a
    # name the model invented, and the error below is the recovery path.
    if (defined $declared_name
        && $declared_name !~ /^(?:mcp_|plugin_)/
        && !$tool_registry->is_emitted_name($declared_name)) {
        log_debug('ToolExecutor',
            "Rejecting non-emitted tool name '$declared_name'");
        return $self->_error_result(
            "Unknown tool: $declared_name (this name is not part of the current tool set). "
            . "Use one of the callable names from the tool definitions, exactly as written there."
        );
    }
    
    # Arguments must be an object. A model can emit a bare string or array,
    # which decodes cleanly and then dies on the first hash access. Reject it
    # here so a direct caller gets an error result instead of an exception.
    unless (ref($arguments) eq 'HASH') {
        my $kind = ref($arguments) eq 'ARRAY' ? 'an array'
            : ref($arguments) ? 'a ' . ref($arguments) . ' reference'
            : defined $arguments ? 'a string' : 'null';
        log_debug('ToolExecutor',
            "Arguments for '$tool_name' decoded to $kind, not an object");
        return $self->_error_result(
            "Tool arguments must be a JSON object of parameter names, but $kind "
            . "was received. Nothing was executed."
        );
    }

    # Fallback alias resolution. Phase 3 in _prepare_tool_round
    # already resolves aliases and injects operation into _parsed_args;
    # this block only runs when ToolExecutor is called directly
    # (bypassing Phase 3 - e.g. from tests). When _parsed_args already
    # has operation set, we skip the redundant resolution.
    my $original_tool_name = $tool_name;
    if (!$arguments->{operation}) {
        my $alias_info = $tool_registry->get_alias_info($tool_name);
        if ($alias_info) {
            log_debug('ToolExecutor', "Alias fallback: '$tool_name' -> '$alias_info->{tool}' with operation='$alias_info->{operation}'");
            $tool_name = $alias_info->{tool};
            $arguments->{operation} = $alias_info->{operation};
        }
    }

    # Canonical tool that owns this call. Phase 3 records it when it resolves
    # an emitted alias; direct callers get it from the registry. Execution and
    # cache invalidation key off the canonical tool, while $tool_name keeps the
    # name the model emitted for logs and action descriptions.
    my $dispatch_tool = $tool_call->{_dispatch_name};
    unless ($dispatch_tool) {
        my $owner = CLIO::Tools::Registry->classify_callable(
            $tool_name, $arguments->{operation});
        $dispatch_tool = $owner ? $owner->{tool} : $tool_name;
    }
    
    # Check if this is an MCP tool (prefixed with mcp_)
    if ($tool_name =~ /^mcp_/ && $self->{mcp_manager}) {
        require CLIO::Tools::MCPBridge;
        
        log_debug('ToolExecutor', "Executing MCP tool: $tool_name");
        
        my $result = CLIO::Tools::MCPBridge->execute_tool(
            $self->{mcp_manager}, $tool_name, $arguments,
            { config => $self->{config}, session => $self->{session} }
        );
        
        my $execution_time_ms = int((time() - $start_time) * 1000);
        
        # Log the MCP tool operation
        $self->_log_tool_operation({
            tool_call_id     => $tool_call_id,
            tool_name        => $tool_name,
            operation        => 'mcp_call',
            parameters       => $arguments,
            output           => { text => $result->{output} || $result->{error} || '' },
            action_description => $result->{action_description} || "MCP tool: $tool_name",
            sent_to_ai       => $result->{output} || $result->{error} || '',
            success          => $result->{success} ? 1 : 0,
            error            => $result->{error},
            execution_time_ms => $execution_time_ms,
        });
        
        if ($result->{success}) {
            my $response = {
                success            => 1,
                output             => $result->{output} || '',
                action_description => $result->{action_description} || "MCP tool: $tool_name",
            };
            return encode_json($response);
        } else {
            return $self->_error_result($result->{error} || 'MCP tool execution failed');
        }
    }
    
    # Check if this is a plugin tool (prefixed with plugin_)
    if ($tool_name =~ /^plugin_/ && $self->{plugin_manager}) {
        require CLIO::Tools::PluginBridge;
        
        log_debug('ToolExecutor', "Executing plugin tool: $tool_name");
        
        my $result = CLIO::Tools::PluginBridge->execute_tool(
            $self->{plugin_manager}, $tool_name, $arguments,
            { config => $self->{config}, session => $self->{session} }
        );
        
        my $execution_time_ms = int((time() - $start_time) * 1000);
        
        # Log the plugin tool operation
        $self->_log_tool_operation({
            tool_call_id     => $tool_call_id,
            tool_name        => $tool_name,
            operation        => 'plugin_call',
            parameters       => $arguments,
            output           => { text => $result->{output} || $result->{error} || '' },
            action_description => $result->{action_description} || "Plugin tool: $tool_name",
            sent_to_ai       => $result->{output} || $result->{error} || '',
            success          => $result->{success} ? 1 : 0,
            error            => $result->{error},
            execution_time_ms => $execution_time_ms,
        });
        
        if ($result->{success}) {
            my $response = {
                success            => 1,
                output             => $result->{output} || '',
                action_description => $result->{action_description} || "Plugin tool: $tool_name",
            };
            return encode_json($response);
        } else {
            return $self->_error_result($result->{error} || 'Plugin tool execution failed');
        }
    }
    
    my $tool = $tool_registry->get_tool($dispatch_tool);
    unless ($tool) {
        # Log unknown tool error
        $self->_log_tool_operation({
            tool_call_id => $tool_call_id,
            tool_name => $original_tool_name,
            operation => 'unknown',
            parameters => $arguments,
            output => {},
            action_description => "Unknown tool: $tool_name",
            sent_to_ai => "ERROR: Unknown tool: $tool_name",
            success => 0,
            error => "Unknown tool: $tool_name",
            execution_time_ms => int((time() - $start_time) * 1000)
        });

        return $self->_error_result("Unknown tool: $tool_name");
    }
    
    # Execute tool with operation from arguments
    if (should_log('DEBUG') && $tool_name eq 'interact') {
        if ($self->{ui}) {
            log_debug('ToolExecutor', "Executing interact with UI available");
        } else {
            log_debug('ToolExecutor', "ERROR: Executing interact but UI is undefined!");
        }
    }
    
    # Get current model from api_manager for tools that need it (e.g., sub-agent spawning)
    my $current_model;
    if ($self->{api_manager} && $self->{api_manager}->can('get_current_model')) {
        $current_model = $self->{api_manager}->get_current_model();
    }

    # Provider travels with the model. A model id alone is not enough to
    # reproduce the parent's endpoint: custom provider aliases (nimo, flip,
    # trillian) are not in the built-in registry, so a child that parses
    # "nimo/local_model" cannot tell that "nimo" names a provider at all.
    my $current_provider;
    if ($self->{api_manager} && $self->{api_manager}->can('get_current_provider')) {
        $current_provider = $self->{api_manager}->get_current_provider();
    }

    # Protect against SIGPIPE from broken broker socket connections during tool execution
    # This prevents crashes when the broker process dies or network fails mid-tool
    local $SIG{PIPE} = 'IGNORE';

    my $result = $tool->execute($arguments, {
        session => $self->{session},
        config => $self->{config},  # Pass config for API keys (web search)
        tool_call_id => $tool_call_id,
        ui => $self->{ui},  # Provide UI for interact
        spinner => $self->{spinner},  # Provide spinner for interactive tools
        broker_client => $self->{broker_client},  # Provide broker for coordination
        file_vault => $self->{file_vault},  # FileVault for undo tracking
        vault_turn_id => $self->{vault_turn_id},  # Current turn ID for vault
        current_model => $current_model,  # Current session model for sub-agents
        current_provider => $current_provider,  # Current session provider (incl. custom aliases)
        api_manager => $self->{api_manager},  # For model capabilities (dynamic chunk sizing)
    });
    
    my $execution_time_ms = int((time() - $start_time) * 1000);
    
    # Handle result
    unless ($result && ref($result) eq 'HASH') {
        # Log invalid result
        $self->_log_tool_operation({
            tool_call_id => $tool_call_id,
            tool_name => $tool_name,
            operation => $arguments->{operation} || 'unknown',
            parameters => $arguments,
            output => {},
            action_description => "Tool returned invalid result",
            sent_to_ai => "ERROR: Tool returned invalid result",
            success => 0,
            error => "Tool returned invalid result",
            execution_time_ms => $execution_time_ms
        });
        
        return $self->_error_result("Tool returned invalid result");
    }
    
    # Validate tool result schema - ensure required fields exist
    # Required: 'success' must exist. 'output' is only required for success=1
    # results (the success branch consumes it). Error results (success=0) only
    # need 'success' and 'error' - the error branch below uses $result->{error}
    # directly and does not need an 'output' field. This matches error_result()
    # in Tool.pm which intentionally doesn't set 'output'.
    my $valid = exists $result->{success}
        && ($result->{success} ? defined $result->{output} : exists $result->{error});
    unless ($valid) {
        log_debug('ToolExecutor', "Tool '$tool_name' returned malformed result (missing success/output/error)");
        $result = {
            success => 0,
            output => "Tool returned malformed result (missing required fields)",
            error => "Internal tool error: malformed result structure",
        };
    }
    
    if ($result->{success}) {
        # Success - return output WITH action_description for UI display
        my $output = $result->{output};
        my $output_was_structured =
            (ref($output) eq 'HASH' || ref($output) eq 'ARRAY') ? 1 : 0;
        
        # Convert complex types to JSON
        if (ref($output) eq 'HASH' || ref($output) eq 'ARRAY') {
            $output = encode_json($output);
        }

        # Merge structured result fields into the payload the model receives.
        # Tools return a human-readable summary plus data (usages, commits,
        # files, messages, ...). Only `output` is forwarded to the model, so
        # dropping those fields turned list_usages into "Found 16 usages" with
        # no locations and search_history into a commit count with no commits.
        # Append them as JSON so the data reaches the model and passes through
        # ToolResultStore truncation with the rest of the output.
        my %extra;
        for my $key (keys %$result) {
            next if $key =~ /\A(?:success|output|error|action_description|expanded_content|metadata|tool_name)\z/;
            # Only structured payloads and totals carry information the
            # summary line does not. Scalars like path or lines_read would
            # just repeat the action description.
            next unless ref($result->{$key}) || $key =~ /\A(?:count|total)\z/;
            $extra{$key} = $result->{$key};
        }
        if (%extra && !$output_was_structured) {
            my $extra_json = eval { encode_json(\%extra) };
            if (defined $extra_json && length $extra_json) {
                if (defined $output && length $output) {
                    $output .= "\n\n" . $extra_json;
                } else {
                    $output = $extra_json;
                }
            }
        }
        
        # === SECURITY: Redact secrets and PII from tool output ===
        # This happens BEFORE sending to AI and logging, ensuring secrets
        # are never exposed to the LLM or stored in logs
        # Levels: strict, standard, api_permissive, pii, off
        # See: /config set redact_level <level>
        my $redact_level = $self->_get_redact_level();
        if ($redact_level ne 'off' && defined $output) {
            $output = redact($output, level => $redact_level);
        }

        $output = $self->_scrub_configured_credentials($output, $redact_level);

        # Store the raw output before potential truncation by ToolResultStore
        my $raw_output = $output;
        
        # Process via ToolResultStore (auto-persist if >8KB)
        # EXCEPT: read_tool_result output must NOT be re-persisted.
        # It already returns chunked data; re-persisting creates an infinite
        # loop where each chunk generates a new toolCallId that the model
        # reads at offset=0, producing another >8KB result, ad infinitum.
        my $operation = $arguments->{operation} || '';
        my $skip_persist = ($operation eq 'read_tool_result');
        
        my $session_id = $self->{session}->{session_id};
        if ($session_id && $tool_call_id && !$skip_persist) {
            $output = $self->{storage}->processToolResult(
                $tool_call_id,
                $output,
                $session_id
            );
        }
        
        # Log successful execution
        if (defined $declared_name && $declared_name ne $tool_name) {
            log_debug('ToolExecutor',
                "Model emitted '$declared_name'; executed as '$tool_name'"
                . " (operation=" . ($arguments->{operation} // '') . ")");
        }
        $self->_log_tool_operation({
            tool_call_id => $tool_call_id,
            tool_name => $tool_name,
            (defined $declared_name && $declared_name ne $tool_name
                ? (emitted_name => $declared_name) : ()),
            operation => $arguments->{operation} || 'unknown',
            parameters => $arguments,
            output => $raw_output,  # Log the FULL output, not the truncated version
            action_description => $result->{action_description} || "Executed $tool_name",
            sent_to_ai => $output,  # This might be truncated/preview
            success => 1,
            execution_time_ms => $execution_time_ms
        });
        
        # Return the output string (will be parsed by WorkflowOrchestrator for display)
        # BUT preserve action_description as metadata for UI display
        # We return JSON with both output and action_description
        my $response = {
            success => 1,  # Include success flag for test verification
            output => $output,
        };
        
        # Add action_description if present (for UI feedback)
        if ($result->{action_description}) {
            $response->{action_description} = $result->{action_description};
        }
        
        # Pass through expanded_content for inline display (e.g. terminal output)
        if ($result->{expanded_content} && ref($result->{expanded_content}) eq 'ARRAY') {
            $response->{expanded_content} = $result->{expanded_content};
        }
        
        # Pass through metadata for display (e.g. file diffs)
        if ($result->{metadata} && ref($result->{metadata}) eq 'HASH') {
            $response->{metadata} = $result->{metadata};
        }
        
        # Invalidate the PromptBuilder skills-section cache when a skill
        # is created or deleted, so the catalog stays fresh on the next
        # system-prompt build. skill_operations is gated on
        # auto_discover_skills in PromptBuilder, so we only need to invalidate
        # when the orchestrator's prompt_builder is present.
        if ($dispatch_tool eq 'skill_operations' && $operation =~ /^(create|delete|load|unload)$/) {
            my $orch = $self->{orchestrator};
            if ($orch && $orch->can('invalidate_tool_cache')) {
                $orch->invalidate_tool_cache();
                log_debug('ToolExecutor', "Invalidated prompt cache after skill_operations.$operation");
            }
        }
        
        return encode_json($response);
    } else {
        # Error - log the failure
        $self->_log_tool_operation({
            tool_call_id => $tool_call_id,
            tool_name => $tool_name,
            (defined $declared_name && $declared_name ne $tool_name
                ? (emitted_name => $declared_name) : ()),
            operation => $arguments->{operation} || 'unknown',
            parameters => $arguments,
            output => $result->{output} || {},
            action_description => $result->{action_description} || "Tool execution failed",
            sent_to_ai => "ERROR: " . ($result->{error} || 'Unknown error'),
            success => 0,
            error => $result->{error} || 'Unknown error',
            execution_time_ms => $execution_time_ms
        });
        
        # Error
        my $error_msg = $result->{error} || 'Unknown error';
        return encode_json({
            success => 0,
            error => $error_msg,
            output => "ERROR: $error_msg",
        });
    }
}

=head2 _execute_read_tool_result

Execute read_tool_result tool - retrieves stored large tool results.

Arguments format:
    {
        "tool_call_id": "call_abc123",
        "offset": 0 (optional),
        "length": 8192 (optional, scales with model context)
    }

=cut

sub _execute_read_tool_result {
    my ($self, $args) = @_;
    
    my $tool_call_id = $args->{tool_call_id};
    
    unless ($tool_call_id) {
        return $self->_error_result("Missing required parameter: tool_call_id");
    }
    
    unless ($self->{session} && $self->{session}->{session_id}) {
        return $self->_error_result("No active session");
    }
    
    my $offset = $args->{offset} || 0;

    # Default chunk size scales with model context window
    my $default_chunk = 8192;
    if ($self->{api_manager} && $self->{api_manager}->can('get_model_capabilities')) {
        my $caps = eval { $self->{api_manager}->get_model_capabilities() };
        if ($caps && $caps->{max_prompt_tokens}) {
            require CLIO::Core::Defaults;
            $default_chunk = CLIO::Core::Defaults::default_chunk_size($caps->{max_prompt_tokens});
        }
    }
    my $length = $args->{length} || $default_chunk;
    
    log_debug('ToolExecutor', "Reading tool result: $tool_call_id, offset=$offset, length=$length");
    
    # Retrieve chunk from storage
    my $chunk = eval {
        $self->{storage}->retrieveChunk(
            $tool_call_id,
            $self->{session}->{session_id},
            $offset,
            $length
        );
    };
    
    if ($@) {
        return $self->_error_result("Failed to retrieve tool result: $@");
    }
    
    # Format as tool result
    my $result = {
        success => 1,
        content => $chunk->{content},
        offset => $chunk->{offset},
        length => $chunk->{length},
        total_length => $chunk->{totalLength},
        has_more => $chunk->{hasMore} ? \1 : \0,
    };
    
    if ($chunk->{nextOffset}) {
        $result->{next_offset} = $chunk->{nextOffset};
        $result->{message} = "Retrieved chunk $offset-" . ($offset + $chunk->{length}) . 
                           " of $chunk->{totalLength}. Use offset=$chunk->{nextOffset} to continue.";
    } else {
        $result->{message} = "Final chunk retrieved.";
    }
    
    return encode_json($result);
}

=head2 _error_result

Generate an error result in JSON format.

Arguments:
- $error_message: Error description

Returns:
- JSON string

=cut

sub _log_tool_operation {
    my ($self, $entry) = @_;
    
    # Only log if ToolLogger is available
    return unless $self->{tool_logger};
    
    # SECURITY: Redact secrets and PII from logged parameters and output.
    # ToolLogger writes to .clio/logs/ in plaintext on disk.  Without this
    # redaction, parameters containing API keys (terminal_operations command
    # strings), file contents (write_file), database connection strings, etc.
    # would be persisted to disk in cleartext — a side-channel data leak.
    #
    # Logs are a persistent, on-disk side channel that outlives the AI
    # context.  Even when the user configures redact_level=pii (so the AI
    # can see API keys in tool output), log files must always use strict
    # redaction to prevent secrets from accumulating on disk.  This is a
    # one-way ratchet: the AI-facing redaction level may be relaxed for
    # workflow convenience, but logs are always maximally redacted.
    #
    # redact_level governs the AI-facing context only. It does not reach this
    # path, including redact_level=off: choosing to show yourself your own keys
    # is not a decision to write them into a log file that outlives the session.
    my $redact_level = 'strict';

    # Redact parameters regardless of ref type: HASH (tool args),
    # ARRAY (list-style args), SCALAR (string ref), or scalar string.
    # Previously only HASH refs were redacted, leaving ARRAY and
    # SCALAR ref parameters unprotected.
    if (exists $entry->{parameters} && defined $entry->{parameters}) {
        if (ref($entry->{parameters})) {
            $entry->{parameters} = redact_any($entry->{parameters}, level => $redact_level);
        } else {
            $entry->{parameters} = redact($entry->{parameters}, level => $redact_level);
        }
    }
    # Also redact scalar string fields, and any ref-valued fields
    # via redact_any (handles HASH/ARRAY/SCALAR refs in output, etc.)
    for my $field (qw(output sent_to_ai error)) {
        if (exists $entry->{$field} && defined $entry->{$field}) {
            if (ref($entry->{$field})) {
                $entry->{$field} = redact_any($entry->{$field}, level => $redact_level);
            } else {
                $entry->{$field} = redact($entry->{$field}, level => $redact_level);
            }
        }
    }
    
    eval {
        $self->{tool_logger}->log($entry);
    };
    if ($@) {
        log_debug('ToolExecutor', "Failed to log tool operation: $@");
    }
}

=head2 _error_result

Return a JSON error result.

=cut

sub _error_result {
    my ($self, $error) = @_;
    
    log_debug('ToolExecutor', "Error: $error");
    
    return encode_json({
        success => 0,
        error => $error,
        output => "ERROR: $error",
    });
}

=head2 _normalize_dual_json_params

Normalize dual JSON parameters (_json variants) to their base form.

This enables agents to pass complex data as JSON objects instead of escaped strings.

Example:
  Agent passes: {content_json: {"key": "value"}}
  System converts to: {content: "{\"key\": \"value\"}"}

Arguments:
- $params: Hashref of tool parameters

Returns:
- Normalized params hashref (deep copy, original unchanged)

=cut

sub _normalize_dual_json_params {
    my ($self, $params) = @_;
    
    return $params unless $params && ref($params) eq 'HASH';
    
    # Deep clone to avoid mutating caller's data
    $params = dclone($params);
    
    # Look for _json parameter variants
    my @param_keys = keys %$params;
    for my $key (@param_keys) {
        # Check if this is a _json variant (e.g., content_json, data_json)
        if ($key =~ /^(.+)_json$/) {
            my $base_key = $1;  # Remove _json suffix
            my $json_value = $params->{$key};
            
            # Skip if both _json and base exist (base takes precedence for backward compat)
            if (exists $params->{$base_key}) {
                log_debug('ToolExecutor', "Both $key and $base_key exist - using $base_key");
                delete $params->{$key};  # Remove _json version
                next;
            }
            
            # Convert JSON object/array to string
            if (ref($json_value) eq 'HASH' || ref($json_value) eq 'ARRAY') {
                log_debug('ToolExecutor', "Normalizing $key -> $base_key (object to string)");
                
                # Serialize the object/array to JSON string
                my $json_string = encode_json($json_value);
                $params->{$base_key} = $json_string;
                delete $params->{$key};  # Remove _json version
            }
            elsif (!ref($json_value)) {
                # Already a string - just move it to base key
                log_debug('ToolExecutor', "Normalizing $key -> $base_key (string to string)");
                $params->{$base_key} = $json_value;
                delete $params->{$key};
            }
        }
    }
    
    return $params;
}

=head2 _normalize_oneof_params

Normalize oneOf type parameters to accept both formats.

This is Phase 2 using standard JSON Schema with oneOf.
A parameter defined with oneOf can accept multiple types:

```perl
{
  "text": {
    "oneOf": [
      {"type": "string"},
      {"type": "object"}
    ]
  }
}
```

Both formats are valid:
  text: {"key": "value"}        <- JSON object
  text: "{\"key\": \"value\"}"  <- JSON string

We normalize both to string format internally.

Arguments:
- $params: Hashref of tool parameters
- $tool_name: Tool name (for looking up parameter schemas)

Returns:
- Normalized params hashref

=cut

sub _normalize_oneof_params {
    my ($self, $params, $tool_name) = @_;
    
    return $params unless $params && ref($params) eq 'HASH';
    return $params unless $tool_name;
    
    # Get tool from registry to check parameter schemas
    my $tool = $self->{tool_registry}->get_tool($tool_name);
    return $params unless $tool;
    
    # Get tool definition to check parameter schemas (cached)
    my $tool_def = $self->_get_cached_tool_definition($tool_name);
    return $params unless $tool_def && $tool_def->{parameters};
    
    my $properties = $tool_def->{parameters}{properties};
    return $params unless $properties && ref($properties) eq 'HASH';
    
    # Check each parameter
    for my $param_name (keys %$params) {
        my $param_def = $properties->{$param_name};
        next unless $param_def && ref($param_def) eq 'HASH';
        
        # Check if this parameter has oneOf with string and object types
        next unless $param_def->{oneOf} && ref($param_def->{oneOf}) eq 'ARRAY';
        
        my $has_string = 0;
        my $has_object = 0;
        
        for my $option (@{$param_def->{oneOf}}) {
            $has_string = 1 if $option->{type} && $option->{type} eq 'string';
            $has_object = 1 if $option->{type} && $option->{type} eq 'object';
        }
        
        # Only process if oneOf includes both string and object
        next unless $has_string && $has_object;
        
        my $param_value = $params->{$param_name};
        
        # If it's a HASH or ARRAY, convert to JSON string
        if (ref($param_value) eq 'HASH' || ref($param_value) eq 'ARRAY') {
            log_debug('ToolExecutor', "oneOf param '$param_name': object -> string");
            
            # Serialize to JSON string
            $params->{$param_name} = encode_json($param_value);
        }
        elsif (!ref($param_value)) {
            # Already a string - optionally validate it's valid JSON
            my $parsed = safe_decode_json($param_value);
            if ($@) {
                # Not JSON or invalid - that's OK, might be plain text
                log_debug('ToolExecutor', "oneOf param '$param_name': plain string (not JSON)");
            } else {
                log_debug('ToolExecutor', "oneOf param '$param_name': valid JSON string (passthrough)");
            }
        }
    }
    
    return $params;
}

=head2 _get_cached_tool_definition

Get cached tool definition to avoid re-fetching on every call.

Arguments:
- $tool_name: Tool name

Returns:
- Tool definition hashref or undef

=cut

sub _get_cached_tool_definition {
    my ($self, $tool_name) = @_;
    
    $self->{_tool_def_cache} ||= {};
    
    unless ($self->{_tool_def_cache}{$tool_name}) {
        my $tool = $self->{tool_registry}->get_tool($tool_name);
        return unless $tool;
        $self->{_tool_def_cache}{$tool_name} = $tool->get_tool_definition();
    }
    
    return $self->{_tool_def_cache}{$tool_name};
}

=head2 _get_redact_level

Get the redaction level from config with backward compatibility.

Returns: 'strict', 'standard', 'api_permissive', 'pii', or 'off'

=cut

sub _get_redact_level {
    my ($self) = @_;
    
    return DEFAULT_REDACT_LEVEL unless $self->{config};
    
    # Check redact_level
    my $level = $self->{config}->get('redact_level');
    if (defined $level && $level =~ /^(strict|standard|api_permissive|pii|off)$/) {
        return $level;
    }

    # Default
    return DEFAULT_REDACT_LEVEL;
}

=head2 _scrub_configured_credentials($output, $level)

Replace every exact occurrence of a configured credential in tool output
with a labelled token. Returns C<$output> unchanged when there is nothing
to do.

    $output = $self->_scrub_configured_credentials($output, $level);

C<redact()> matches key I<shapes>. A shape only gets matched once someone
has described it, and providers introduce new formats regularly, so a key
that matches no pattern passes straight through a level that promises to
redact API keys. A configured value is known exactly, so matching it
exactly cannot miss regardless of format.

There are two independent reasons to scrub a known value, and either one
is sufficient:

=over 4

=item * The redaction level puts API keys in scope. The level decides via
the redactor's own table rather than a hardcoded name, which keeps
C<api_permissive> doing what it exists to do and keeps C<off> an honest
opt-out.

=item * C<block_credential_egress> is armed. That setting refuses any
request whose body carries a configured value, so a key retained here
cannot reach the model as part of a tool result. It reaches the egress
guard instead, and the request is refused. Scrubbing is the only outcome
that lets the tool result through.

=back

The second case is what keeps C<redact_level> of C<off> from being a
half-promise. C<off> is a statement about pattern-based rewriting, not a
decision to keep a credential the process already holds exactly in
conversation history. When the guard is armed the two would otherwise
contradict, and the contradiction resolves as a failed request.

The combination that still bypasses both is C<redact_level=api_permissive>
with C<block_credential_egress=0>: the agent works with keys and the guard
does not stand in the way. That pairing is coherent and is left alone.

Short configured values are skipped by
L<CLIO::Security::SecretRedactor/redact_known_secrets>. A local provider
whose key is C<1234> would otherwise rewrite every 1234 in a tool result.

=cut

sub _scrub_configured_credentials {
    my ($self, $output, $level) = @_;
    return $output unless defined $output && length $output;
    return $output unless $self->{config};

    my $level_says_scrub =
        CLIO::Security::SecretRedactor->level_redacts_api_keys($level);

    # Undefined means the default (armed), matching APIManager's guard.
    my $guard_armed = $self->{config}->get('block_credential_egress');
    $guard_armed = 1 unless defined $guard_armed;

    return $output unless $level_says_scrub || $guard_armed;

    my %secrets = eval { $self->{config}->credential_values };
    return $output unless %secrets;

    my ($scrubbed, $hits) = redact_known_secrets($output, secrets => \%secrets);
    return $output unless $hits;

    log_debug('ToolExecutor',
        "Scrubbed $hits configured credential occurrence(s) from tool output"
        . ($level_says_scrub ? '' : ' (retained by redact_level, scrubbed because block_credential_egress is armed)'));
    return $scrubbed;
}

1;

__END__

=head1 TOOL → PROTOCOL MAPPING

file_operations:
    read   → [FILE_OP:read:path=<base64>]
    write  → [FILE_OP:write:path=<base64>:content=<base64>]
    list   → [FILE_OP:list:path=<base64>]
    search → [Not yet implemented]

git_operations:
    all → [GIT:action=<operation>:params=<base64_json>]
    
url_fetch:
    all → [URL_FETCH:action=fetch:params=<base64_url>]

=head1 RESULT FORMAT

Success:
    {
        "success": true,
        "content": "file contents...",
        "data": { ... },
        "message": "Optional message"
    }

Error:
    {
        "success": false,
        "error": "Error description"
    }

=head1 INTEGRATION

This module completes the tool calling pipeline:

    AI → tool_call → ToolExecutor → Protocol → Handler → Result → ToolExecutor → AI

Task 1: ✓ Tool Registry (defines tools)
Task 2: ✓ WorkflowOrchestrator (manages loop)
Task 3: ✓ APIManager (sends/receives tools)
Task 4: ✓ THIS MODULE (executes tools)
Task 5: ⏳ Testing
Task 6: ⏳ Cleanup

=head1 AUTHOR

Fewtarius

=head1 LICENSE

GPL-3.0-only

=cut

1;
