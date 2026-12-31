# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::ToolCallExtractor;

use strict;
use warnings;
use utf8;
use CLIO::Util::JSON qw(encode_json decode_json safe_decode_json);
use CLIO::Core::Logger qw(log_debug log_warning);

=encoding UTF-8

=head1 NAME

CLIO::Core::ToolCallExtractor - Extract tool calls from AI response text

=head1 DESCRIPTION

Parses various tool call formats from AI-generated text content.
Supports multiple formats for compatibility with different LLM providers:

- OpenAI structured format (already handled by APIManager)
- `[tool_name operation]` + JSON block (CLIO legacy format)
- `<tool_call>...</tool_call>` XML tags (llama.cpp, Qwen)
- `<invoke name="...">...</invoke>` XML tags (MiniMax)
- `<｜DSML｜...tool_calls>...<｜DSML｜...invoke name="...">...</invoke>...</｜DSML｜...tool_calls>` (DeepSeek V3.2/V4)
- `CALL tool_name: {...}` format
- JSON code blocks with tool calls

Based on SAM's ToolCallExtractor.swift pattern.

=head1 DSML FORMAT

DeepSeek emits its tool calls as DSML markup when the chat template is
served through paths that don't strip the DSML tokens before reaching
the OpenAI-compat API layer (sglang without --tool-call-parser deepseekv32,
vllm without --tool-parser-plugin deepseek_v32, NVIDIA proxy with NIM
DeepSeek models, and certain local inference setups). When that happens
the markup leaks into delta.content instead of the structured
delta.tool_calls field, and clients that don't understand DSML render
raw `<｜DSML｜...>` to the user and never invoke the tool.

DSML uses U+FF5C FULLWIDTH VERTICAL LINE characters as delimiters:

    <｜DSML｜tool_calls>
    <｜DSML｜invoke name="get_weather">
    <｜DSML｜parameter name="city" string="true">Shanghai</｜DSML｜parameter>
    <｜DSML｜parameter name="unit" string="false">"celsius"</｜DSML｜parameter>
    </｜DSML｜invoke>
    </｜DSML｜tool_calls>

The official DeepSeek V4 spec uses single-DSML for all wrappers, but the
model in practice emits double-DSML (`<｜DSML｜｜DSML｜tool_calls>` and
`<｜DSML｜｜DSML｜invoke>`) for the outer wrappers and single-DSML for
parameter tags. Both forms are accepted; parameters are always single
DSML. The `string="true"|"false"` attribute hints whether the value is
a literal string (true) or a JSON-encoded value (false).

Reference: https://docs.vllm.ai/en/latest/api/vllm/parser/deepseek_v32/

=head1 SYNOPSIS

    my $extractor = CLIO::Core::ToolCallExtractor->new(debug => 1);
    
    my $result = $extractor->extract($ai_content);
    # Returns: {
    #   tool_calls => [...],      # Array of structured tool calls
    #   cleaned_content => "...", # Content with tool calls removed
    #   format => "..."           # Detected format
    # }

=cut

sub new {
    my ($class, %opts) = @_;

    return bless {
        debug => $opts{debug} || 0,
        known_tools => $opts{known_tools} || [],
        # Optional. Text formats name a grouping tool plus an operation
        # ("[file_operations read_file]"); the registry knows which callable
        # that pair is published as. Resolving here - where the parser already
        # knows it is reading text - keeps that compatibility out of the
        # dispatcher, which must stay strict so a model that invents a name
        # gets a real error instead of a silent redirect.
        registry => $opts{registry},
    }, $class;
}

=head2 _resolve_callable

Map a grouping tool name plus an operation to the callable the registry
publishes for it.

Arguments:
- $tool_name: name as written in the text format
- $operation: operation as written, or undef

Returns: (callable_name, resolved_boolean). When the pair does not resolve,
the original name is returned so dispatch produces an honest error.

=cut

sub _resolve_callable {
    my ($self, $tool_name, $operation) = @_;

    my $registry = $self->{registry};
    return ($tool_name, 0) unless $registry && defined $operation;

    my $callable = $registry->get_operation_callable($tool_name, $operation);
    return ($callable, 1) if $callable;

    return ($tool_name, 0);
}

=head2 extract

Extract tool calls from AI response content.

Arguments:
- $content: AI response text

Returns: Hashref with:
- tool_calls: Array of tool call hashrefs (OpenAI format)
- cleaned_content: Content with tool calls removed
- format: Detected format string

=cut

sub extract {
    my ($self, $content) = @_;
    
    return {
        tool_calls => [],
        cleaned_content => $content,
        format => 'none'
    } unless $content && $content =~ /\S/;
    
    log_debug('ToolCallExtractor', "Analyzing content for tool calls");
    
    # Try each format in order of specificity
    
    # 1. XML tag format: <tool_call>...</tool_call>
    if ($content =~ /<tool_call>/) {
        log_debug('ToolCallExtractor', "Detected XML tool_call format");
        return $self->_extract_xml_format($content);
    }

    # 1a. DSML format: <｜DSML｜...tool_calls>...<｜DSML｜...invoke name="...">...</invoke>...</｜DSML｜...tool_calls>
    # Checked before the plain XML invoke format because DSML markers are
    # more specific; if the model emitted DSML (with or without the
    # double-DSML wrapper variant) we want the DSML parser, not the
    # plain-invoke parser that would otherwise match the inner <invoke>
    # tags.
    if ($content =~ /\x{FF5C}DSML\x{FF5C}/) {
        log_debug('ToolCallExtractor', "Detected DSML tool_calls format");
        return $self->_extract_dsml_format($content);
    }

    # 1b. XML invoke format: <invoke name="...">...</invoke>
    if ($content =~ /<invoke\s+name=/i) {
        log_debug('ToolCallExtractor', "Detected XML invoke format");
        return $self->_extract_invoke_format($content);
    }
    
    # 2. CLIO format: [tool_name operation]\n{...}
    if ($content =~ /\[(\w+)\s+(\w+)\]/) {
        log_debug('ToolCallExtractor', "Detected CLIO [tool_name operation] format");
        return $self->_extract_clio_format($content);
    }
    
    # 3. CALL format: CALL tool_name: {...}
    if ($content =~ /\bCALL\s+(\w+):/i) {
        log_debug('ToolCallExtractor', "Detected CALL tool_name format");
        return $self->_extract_call_format($content);
    }
    
    # 4. JSON code block format: ```json\n[{...}]\n```
    if ($content =~ /```(?:json)?\s*\n/) {
        log_debug('ToolCallExtractor', "Detected JSON code block format");
        return $self->_extract_json_blocks($content);
    }
    
    log_debug('ToolCallExtractor', "No tool calls detected");
    return {
        tool_calls => [],
        cleaned_content => $content,
        format => 'none'
    };
}

=head2 _extract_xml_format

Extract <tool_call>...</tool_call> XML format.

Format:
    <tool_call>
    {
      "name": "tool_name",
      "arguments": {...}
    }
    </tool_call>

=cut

sub _extract_xml_format {
    my ($self, $content) = @_;
    
    my @tool_calls = ();
    my $cleaned = $content;
    
    # Extract all <tool_call>...</tool_call> blocks
    while ($content =~ /<tool_call>\s*(.+?)\s*<\/tool_call>/gs) {
        my $json_str = $1;
        
        # Pre-validation: skip if the content doesn't look like a tool call
        # JSON object. Real tool calls always start with '{' and contain
        # a "name" key. This filters out code fragments that happen to
        # be between backtick tags but aren't valid tool calls.
        if ($json_str !~ /^\s*\{.*\}\s*$/s) {
            log_debug('ToolCallExtractor', "Skipping non-JSON content in tool_call block");
            next;
        }
        # No \b before the quote: a word boundary needs a word character on
        # exactly one side, and in JSON the character preceding "name" is '{'
        # or ','. With \b the guard matches nothing and every block is skipped.
        if ($json_str !~ /"name"\s*:/) {
            log_debug('ToolCallExtractor', "Skipping content without name key in tool_call block");
            next;
        }

        log_debug('ToolCallExtractor', "Found XML tool_call block");

        # Parse JSON
        my $data = safe_decode_json($json_str);
        if ($@) {
            log_debug('ToolCallExtractor', "Failed to parse XML tool_call JSON: $@");
            next;
        }
       
       # Convert to OpenAI format
       if ($data->{name}) {
            # Guard: reject extracted tool calls with suspicious names.
            # The regex above can match backtick-quoted code fragments when
            # the model discusses tool call syntax (e.g. quoting Perl
            # source that contains the literal tag delimiters). These
            # "tool calls" have valid JSON (like {"key":"value"}) but
            # garbage names that are not real tool identifiers.
            unless ($data->{name} =~ /^[a-zA-Z_][a-zA-Z0-9_-]*$/) {
                log_debug('ToolCallExtractor',
                    "Rejecting extracted tool call with invalid name: " .
                    substr($data->{name}, 0, 80));
                next;
            }
            # If we have a list of known tools, verify the extracted name
            # is actually a registered tool. This prevents false positives
            # when the model discusses tool call syntax in code blocks.
            if (@{$self->{known_tools}}) {
                my $name = $data->{name};
                my $is_known = 0;
                for my $kt (@{$self->{known_tools}}) {
                    if (($kt->{name} // '') eq $name) { $is_known = 1; last; }
                    if (($kt->{function}{name} // '') eq $name) { $is_known = 1; last; }
                }
                unless ($is_known) {
                    log_debug('ToolCallExtractor',
                        "Rejecting extracted tool call with unknown tool: " . $name);
                    next;
                }
            }
           my $arguments = $data->{arguments};
            if (ref($arguments) eq 'HASH' || ref($arguments) eq 'ARRAY') {
                $arguments = encode_json($arguments);
            }
            
            push @tool_calls, {
                id => $data->{id} || $self->_generate_id(),
                type => 'function',
                function => {
                    name => $data->{name},
                    arguments => $arguments || '{}'
                }
            };
        }
    }
    
    # Remove tool_call blocks from content
    $cleaned =~ s/<tool_call>.*?<\/tool_call>//gs;
    $cleaned =~ s/^\s+|\s+$//g;  # Trim
    
    return {
        tool_calls => \@tool_calls,
        cleaned_content => $cleaned,
        format => 'xml'
    };
}

=head2 _extract_invoke_format

Extract <invoke name="...">...</invoke> XML format (used by MiniMax, etc.).

Format:
    <invoke name="file_operations">
        <parameter name="operation">grep_search</parameter>
        <parameter name="path">src/file.c</parameter>
        <parameter name="pattern">search</parameter>
    </invoke>

=cut

sub _extract_invoke_format {
    my ($self, $content) = @_;
    
    my @tool_calls = ();
    my $cleaned = $content;
    
    # Match <invoke name="tool_name">...</invoke>
    # Using a non-greedy match that handles nested parameters
    while ($content =~ /<invoke\s+name="([^"]+)"[^>]*>\s*(.*?)\s*<\/invoke>/gis) {
        my ($tool_name, $params_xml) = ($1, $2);
        
        log_debug('ToolCallExtractor', "Found invoke format: $tool_name");
        
        # Extract <parameter name="key">value</parameter> pairs
        my %params;
        while ($params_xml =~ /<parameter\s+name="([^"]+)"[^>]*>([^<]*)<\/parameter>/gis) {
            my ($key, $value) = ($1, $2);
            $params{$key} = $value;
        }
        
        # Also handle self-closing <parameter name="key" /> format
        while ($params_xml =~ m{<parameter\s+name="([^"]+)"[^>]*\s*/>}gis) {
            my $key = $1;
            $params{$key} = '' unless exists $params{$key};
        }
        
        next unless %params;
        
        my $arguments_json = encode_json(\%params);
        
        push @tool_calls, {
            id => $self->_generate_id(),
            type => 'function',
            function => {
                name => $tool_name,
                arguments => $arguments_json
            }
        };
    }
    
    # Remove invoke blocks from content
    $cleaned =~ s/<invoke\s+name="[^"]+"[^>]*>.*?<\/invoke>//gis;
    $cleaned =~ s/^\s+|\s+$//g;
    
    return {
        tool_calls => \@tool_calls,
        cleaned_content => $cleaned,
        format => 'invoke'
    };
}

=head2 _extract_dsml_format

Extract DeepSeek DSML tool call format.

Format:
    <｜DSML｜tool_calls>
    <｜DSML｜invoke name="tool_name">
    <｜DSML｜parameter name="key" string="true">value</｜DSML｜parameter>
    </｜DSML｜invoke>
    </｜DSML｜tool_calls>

Both single-DSML (`<｜DSML｜tool_calls>`, V3.2 spec) and double-DSML
(`<｜DSML｜｜DSML｜tool_calls>`, V4 model output) wrappers are accepted.
Parameters always use single-DSML.

The `string="true"` attribute on a parameter means the value is a literal
string and is taken verbatim. `string="false"` means the value is a
JSON-encoded value (number, object, array, etc.) which is decoded.

=cut

sub _extract_dsml_format {
    my ($self, $content) = @_;

    my @tool_calls = ();
    my $cleaned = $content;

    # We build the regex patterns as strings and use qr// with /s only
    # (never /g at the qr// level). Combining /g with string-interpolated
    # ｜DSML｜ patterns inside qr// triggers a perl parser bug on the
    # trailing flag, so we let /g be supplied at the match site instead.
    #
    # Whitespace inside tags is allowed (e.g. `<｜DSML｜invoke  name="x">`
    # with extra spaces, `</invoke  >` before the closing angle) to match
    # real-world model output - the official spec is strict but the model
    # occasionally injects spaces, especially at token boundaries.
    my $dsml         = "\x{FF5C}DSML\x{FF5C}";
    my $block_start  = "<${dsml}(?:${dsml})?\\s*tool_calls\\s*>";
    my $block_end    = "</${dsml}(?:${dsml})?\\s*tool_calls\\s*>";
    my $invoke_open  = "<${dsml}(?:${dsml})?\\s*invoke\\s+name=\"([^\"]+)\"\\s*>";
    my $invoke_close = "</${dsml}\\s*invoke\\s*>";
    my $param_re     = qr/<${dsml}\s*parameter\s+name="([^"]+)"\s+string="(true|false)"\s*>(.*?)<\/${dsml}\s*parameter\s*>/s;

    # Combined regex finds each invoke with its closing tag. Using /s
    # so the body of an invoke (parameter values containing JSON or
    # shell pipes) can span newlines; the explicit close tag is what
    # terminates the non-greedy capture.
    my $invoke_full = "$invoke_open(.*?)$invoke_close";

    # Walk through every <｜DSML｜...tool_calls>...</｜DSML｜...tool_calls>
    # block. Two passes: first collect complete blocks (open + matching
    # close), then any unclosed opener to end-of-content (truncated stream).
    # The second pass only fires when the first pass found nothing - if a
    # complete block exists its opener is already consumed by pass 1, so
    # pass 2 would otherwise double-count the same invokes.
    my @blocks;
    {
        # Match complete <tool_calls>...</tool_calls> pairs.
        my $pattern = "(${block_start})(.*?)(${block_end})";
        while ($content =~ /$pattern/sg) {
            push @blocks, { body => $2, complete => 1 };
        }
    }
    if (!@blocks) {
        # Match an unclosed opener to end-of-content (truncated stream).
        my $pattern = "(${block_start})(.*)\\z";
        while ($content =~ /$pattern/sg) {
            my $body = $2;
            next if length($body) == 0;
            push @blocks, { body => $body, complete => 0 };
        }
    }

    for my $block (@blocks) {
        my $body = $block->{body};
        log_debug('ToolCallExtractor', "Found DSML tool_calls block (complete=" . ($block->{complete} ? 1 : 0) . ")");

        # Find each <｜DSML｜...invoke name="X">...</｜DSML｜invoke>.
        # Parameters live inside each invoke's body.
        while ($body =~ /$invoke_full/sg) {
            my $tool_name = $1;
            my $params_xml = $2;

            log_debug('ToolCallExtractor', "Found DSML invoke: $tool_name");

            my %params;
            while ($params_xml =~ /$param_re/g) {
                my ($pname, $ptype, $pvalue) = ($1, $2, $3);

                if ($ptype eq 'true') {
                    $params{$pname} = $pvalue;
                }
                else {
                    # string="false" -> JSON value
                    my $decoded = safe_decode_json($pvalue);
                    if ($@ || !defined $decoded) {
                        log_debug('ToolCallExtractor',
                            "DSML parameter '$pname' marked string=false but value is not valid JSON ($pvalue); keeping raw value");
                        $params{$pname} = $pvalue;
                    }
                    else {
                        $params{$pname} = $decoded;
                    }
                }
            }

            next unless %params;

            my $arguments_json = encode_json(\%params);

            push @tool_calls, {
                id => $self->_generate_id(),
                type => 'function',
                function => {
                    name => $tool_name,
                    arguments => $arguments_json
                }
            };
        }
    }

    # Strip the entire DSML region(s) from cleaned_content. We delete any
    # <｜DSML｜...tool_calls>...</｜DSML｜...tool_calls> blocks we matched
    # plus any stray closing tags that lost their opener (defensive - the
    # streaming pipeline should already have hidden these). Anything left
    # in $cleaned is prose the model intended for the user.
    my $block_pair_re = "${block_start}.*?${block_end}";
    $cleaned =~ s/$block_pair_re//gs;
    # Handle the malformed-but-completed case (block opener without
    # matching close) by deleting from the opener to end-of-content.
    $cleaned =~ s/$block_start.*\z//s;
    $cleaned =~ s/$block_end//g;
    $cleaned =~ s/^\s+|\s+$//g;

    return {
        tool_calls => \@tool_calls,
        cleaned_content => $cleaned,
        format => 'dsml'
    };
}

=head2 _extract_clio_format

Extract CLIO format: [tool_name operation]\n{...}

Format:
    [todo_operations write]
    {
      "operation": "write",
      "todoList": [...]
    }

=cut

sub _extract_clio_format {
    my ($self, $content) = @_;
    
    my @tool_calls = ();
    my $cleaned = $content;
    
    # Match [tool_name operation] followed by optional newlines and then a JSON block
    while ($content =~ /\[(\w+)\s+(\w+)\]\s*\n?\s*(\{(?:[^{}]|(?3))*\}|\[(?:[^\[\]]|(?3))*\])/gs) {
        my ($tool_name, $operation, $json_str) = ($1, $2, $3);
        
        log_debug('ToolCallExtractor', "Found CLIO format: [$tool_name $operation]");

        # The bracketed form names the grouping tool. Emit the callable the
        # registry publishes for that operation, and drop the textual
        # 'operation' key: a per-operation callable takes only its own
        # parameters, while a consolidated callable keeps the key.
        my ($callable, $resolved) = $self->_resolve_callable($tool_name, $operation);
        
        # The JSON might already contain the operation, or we need to wrap it
        my $arguments_data = safe_decode_json($json_str);
        if ($@) {
            log_debug('ToolCallExtractor', "Failed to parse CLIO format JSON: $@");
            next;
        }
        
        # Ensure operation field is set if not already present
        if (ref($arguments_data) eq 'HASH' && !exists $arguments_data->{operation}) {
            $arguments_data->{operation} = $operation;
        }
        if ($resolved && ref($arguments_data) eq 'HASH') {
            delete $arguments_data->{operation};
        }
        
        # Re-encode as JSON string
        my $arguments_json = encode_json($arguments_data);
        
        push @tool_calls, {
            id => $self->_generate_id(),
            type => 'function',
            function => {
                name => $callable,
                arguments => $arguments_json
            }
        };
    }
    
    # Remove [tool_name operation] + JSON blocks from content
    $cleaned =~ s/\[(\w+)\s+(\w+)\]\s*\n?\s*(\{(?:[^{}]|(?3))*\}|\[(?:[^\[\]]|(?3))*\])//gs;
    $cleaned =~ s/^\s+|\s+$//g;
    
    return {
        tool_calls => \@tool_calls,
        cleaned_content => $cleaned,
        format => 'clio'
    };
}

=head2 _extract_call_format

Extract CALL format: CALL tool_name: {...}

Format:
    CALL file_operations: {
      "operation": "read",
      "path": "file.txt"
    }

=cut

sub _extract_call_format {
    my ($self, $content) = @_;
    
    my @tool_calls = ();
    my $cleaned = $content;
    
    # Match CALL tool_name: followed by JSON
    while ($content =~ /\bCALL\s+(\w+):\s*(\{(?:[^{}]|(?2))*\}|\[(?:[^\[\]]|(?2))*\])/gsi) {
        my ($tool_name, $json_str) = ($1, $2);
        
        log_debug('ToolCallExtractor', "Found CALL format: CALL $tool_name");
        
        # Validate JSON
        my $arguments_data = safe_decode_json($json_str);
        if ($@) {
            log_debug('ToolCallExtractor', "Failed to parse CALL format JSON: $@");
            next;
        }

        # CALL names the grouping tool and carries the operation inside the
        # JSON, so resolve after parsing. When the pair resolves to a
        # per-operation callable, the operation key is not part of that
        # callable's parameters and is dropped.
        my $callable = $tool_name;
        if (ref($arguments_data) eq 'HASH' && length($arguments_data->{operation} // '')) {
            my ($resolved_name, $resolved) = $self->_resolve_callable($tool_name, $arguments_data->{operation});
            if ($resolved) {
                $callable = $resolved_name;
                delete $arguments_data->{operation};
                $json_str = encode_json($arguments_data);
            }
        }

        push @tool_calls, {
            id => $self->_generate_id(),
            type => 'function',
            function => {
                name => $callable,
                arguments => $json_str
            }
        };
    }
    
    # Remove CALL blocks from content
    $cleaned =~ s/\bCALL\s+(\w+):\s*(\{(?:[^{}]|(?2))*\}|\[(?:[^\[\]]|(?2))*\])//gsi;
    $cleaned =~ s/^\s+|\s+$//g;
    
    return {
        tool_calls => \@tool_calls,
        cleaned_content => $cleaned,
        format => 'call'
    };
}

=head2 _extract_json_blocks

Extract tool calls from JSON code blocks.

Format:
    ```json
    [{
      "name": "tool_name",
      "arguments": {...}
    }]
    ```

=cut

sub _extract_json_blocks {
    my ($self, $content) = @_;
    
    my @tool_calls = ();
    my $cleaned = $content;
    
    # Match ```json or ``` followed by JSON
    while ($content =~ /```(?:json)?\s*\n(.+?)\n```/gs) {
        my $json_str = $1;
        
        log_debug('ToolCallExtractor', "Found JSON code block");
        
        # Parse JSON
        my $data = safe_decode_json($json_str);
        if ($@) {
            log_debug('ToolCallExtractor', "Not a valid JSON block: $@");
            next;
        }
        
        # Check if it's tool call format
        my @calls = ref($data) eq 'ARRAY' ? @$data : ($data);
        
        for my $call (@calls) {
            next unless ref($call) eq 'HASH';
            next unless $call->{name};
            
            my $arguments = $call->{arguments};
            if (ref($arguments) eq 'HASH' || ref($arguments) eq 'ARRAY') {
                $arguments = encode_json($arguments);
            }
            
            push @tool_calls, {
                id => $call->{id} || $self->_generate_id(),
                type => 'function',
                function => {
                    name => $call->{name},
                    arguments => $arguments || '{}'
                }
            };
        }
    }
    
    # Only remove code blocks if they contained tool calls
    if (@tool_calls) {
        $cleaned =~ s/```(?:json)?\s*\n.+?\n```//gs;
        $cleaned =~ s/^\s+|\s+$//g;
    }
    
    return {
        tool_calls => \@tool_calls,
        cleaned_content => $cleaned,
        format => 'json_block'
    };
}

=head2 _generate_id

Generate a unique tool call ID.

=cut

sub _generate_id {
    my ($self) = @_;
    
    # Generate random ID similar to OpenAI format
    return sprintf('call_%s', join('', map { ('a'..'z', 0..9)[rand 36] } 1..24));
}

1;
