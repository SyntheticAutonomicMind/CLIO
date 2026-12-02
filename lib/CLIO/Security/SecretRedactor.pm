package CLIO::Security::SecretRedactor;

# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use Exporter 'import';
use CLIO::Core::Logger qw(log_debug);

our @EXPORT_OK = qw(redact redact_any redact_known_secrets find_known_secrets redact_structure get_redactor DEFAULT_REDACT_LEVEL MIN_SECRET_LENGTH);

=encoding UTF-8

=head1 NAME

CLIO::Security::SecretRedactor - Automatic secret and PII redaction with configurable levels

=head1 DESCRIPTION

Automatically detects and redacts sensitive information from text before
display or transmission to AI providers. Supports multiple redaction levels:

=over 4

=item * B<strict> - Redact everything (PII, crypto, API keys, tokens)

=item * B<standard> - Same as strict (recommended for most use cases)

=item * B<api_permissive> - Allow API keys/tokens to pass through (PII/crypto still redacted)

=item * B<pii> - Only redact PII (SSN, credit cards, phone, email)

=item * B<off> - No redaction (use with extreme caution)

=back

Pattern categories:

- B<pii_patterns>: SSN, phone numbers, credit cards, email addresses, UK NI numbers
- B<crypto_patterns>: Private keys, database connection strings with passwords
- B<api_key_patterns>: AWS, GitHub, Stripe, Google, OpenAI, Anthropic, Slack, Discord, etc.
- B<token_patterns>: JWT, Bearer tokens, Basic auth headers

Performance: ~10 MB/s throughput, <1ms for typical 10KB tool output.

=head1 SYNOPSIS

    use CLIO::Security::SecretRedactor qw(redact redact_any);
    
    # Simple text redaction (uses default level from config or 'pii')
    my $safe = redact("api_key=sk_live_abc123def456");
    
    # Redact with specific level
    my $safe = redact($text, level => 'strict');
    
    # Redact any data structure (for tool results)
    my $safe_result = redact_any($hash_ref, level => 'standard');

=head1 REDACTION LEVELS

    ┌─────────────────┬────────┬──────────┬───────────────┬─────┬─────┐
    │ Category        │ strict │ standard │ api_permissive│ pii │ off │
    ├─────────────────┼────────┼──────────┼───────────────┼─────┼─────┤
    │ PII             │ redact │ redact   │ redact        │redct│     │
    │ Private keys    │ redact │ redact   │ redact        │     │     │
    │ DB passwords    │ redact │ redact   │ redact        │     │     │
    │ API keys        │ redact │ redact   │ allow         │     │     │
    │ Tokens          │ redact │ redact   │ allow         │     │     │
    └─────────────────┴────────┴──────────┴───────────────┴─────┴─────┘

=cut

# Singleton instance
my $_instance;

# Whitelist of safe values that should never be redacted
my %WHITELIST = map { $_ => 1 } qw(
    example test demo sample mock localhost
    127.0.0.1 ::1 0.0.0.0
    development staging production
    readme license changelog undefined
    placeholder dummy foobar redacted
    true false null
);

# Valid redaction levels
my %VALID_LEVELS = map { $_ => 1 } qw(strict standard api_permissive pii off);

# Default redaction level — single source of truth for the entire project.
# ToolExecutor._get_redact_level() and Config.DEFAULT_CONFIG should both
# reference this constant rather than hardcoding their own defaults.
use constant DEFAULT_REDACT_LEVEL => 'standard';

# Shortest configured value that redact_known_secrets() will substitute.
#
# The literal scrub replaces exact occurrences of a configured credential,
# so a short configured value is indistinguishable from ordinary text: a
# local provider whose key is "1234" would otherwise rewrite every 1234 in
# a tool result (ports, ids, hex fragments, line counts). 20 matches the
# lower bound already used by the API-key patterns below, and every real
# vendor key in circulation is longer. A caller that genuinely holds a
# short credential can lower the floor per call with min_length => N.
use constant MIN_SECRET_LENGTH => 20;

#
# === PATTERN CATEGORIES ===
#

# PII (Personally Identifiable Information) - Most critical
my @PII_PATTERNS = (
    # Email addresses (greedy match for TLD)
    qr/\b[a-zA-Z0-9._%+-]+\@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,63}\b/,
    
    # US Social Security Numbers
    qr/\b\d{3}-\d{2}-\d{4}\b/,
    
    # US Phone numbers (various formats) - require formatting/separators, not bare 10-digit numbers
    qr/(?:\+1[-.\s]?)?(?:\(\d{3}\)[-.\s]?\d{3}[-.\s]?\d{4}|\d{3}[-.\s]\d{3}[-.\s]\d{4})/,
    
    # Credit card numbers (16 digits, various separators)
    qr/\b\d{4}[\s-]?\d{4}[\s-]?\d{4}[\s-]?\d{4}\b/,
    
    # UK National Insurance numbers
    qr/\b[A-CEGHJ-PR-TW-Z]{2}\s?\d{2}\s?\d{2}\s?\d{2}\s?[A-D]\b/i,
);

# Cryptographic material and database credentials - Very sensitive
# Note: Some patterns use /s modifier for multi-line matching
my @CRYPTO_PATTERNS = (
    # PEM-encoded private keys - FULL BLOCK (multi-line)
    # Matches from -----BEGIN...PRIVATE KEY----- through -----END...PRIVATE KEY-----
    # The .*? is non-greedy to match the smallest block
    qr/-----BEGIN\s+(?:RSA\s+|DSA\s+|EC\s+|OPENSSH\s+|ENCRYPTED\s+)?PRIVATE\s+KEY-----.*?-----END\s+(?:RSA\s+|DSA\s+|EC\s+|OPENSSH\s+|ENCRYPTED\s+)?PRIVATE\s+KEY-----/s,
    
    # PostgreSQL connection strings with password
    qr|postgres(?:ql)?://[^:]+:[^@]+@[^\s/]+|,
    
    # MySQL connection strings with password
    qr|mysql://[^:]+:[^@]+@[^\s/]+|,
    
    # MongoDB connection strings with password
    qr|mongodb(?:\+srv)?://[^:]+:[^@]+@[^\s/]+|,
    
    # Redis connection strings with password
    qr|redis://:[^@]+@[^\s/]+|,
    qr|redis://[^:]+:[^@]+@[^\s/]+|,
    
    # ODBC connection strings with password
    qr/(?i)(?:Password|Pwd)\s*=\s*[^;'"\s]{8}/,
    
    # Password assignments (match entire assignment)
    qr/(?i)(?:password|passwd|pwd)\s*[:=]\s*["']?[^\s'"]{8}["']?/,
);

# API Keys - Can be needed for legitimate agent work
my @API_KEY_PATTERNS = (
    # AWS Access Key ID (always starts with AKIA)
    qr/AKIA[0-9A-Z]{16}/,
    
    # AWS Secret Access Key (40 chars after assignment)
    qr/(?i)aws[_-]?secret[_-]?(?:access[_-]?)?key\s*[:=]\s*["']?[a-zA-Z0-9+\/]{40}["']?/,
    
    # GitHub tokens (Personal, OAuth, etc.)
    qr/gh[pous]_[a-zA-Z0-9]{36}/,
    
    # GitHub fine-grained tokens (newer format)
    qr/github_pat_[a-zA-Z0-9]{22}_[a-zA-Z0-9]{59}/,
    
    # Stripe keys (live and test)
    qr/sk_(?:live|test)_[0-9a-zA-Z]{24}/,
    qr/pk_(?:live|test)_[0-9a-zA-Z]{24}/,
    qr/rk_(?:live|test)_[0-9a-zA-Z]{24}/,
    
    # Google Cloud API keys
    qr/AIza[0-9A-Za-z\-_]{35}/,
    
    # OpenAI API keys
    # Lengths vary by provider and change over time. An exact-length quantifier
    # silently misses any key that is not exactly that long, and worse, a label
    # pattern that consumes a fixed width can leave the tail of a real key
    # visible while looking redacted. Match the whole token instead.
    qr/sk-[a-zA-Z0-9]{20,}/,
    qr/sk-proj-[a-zA-Z0-9\-_]{20,}/,
    
    # Anthropic API keys
    qr/sk-ant-[a-zA-Z0-9\-_]{20,}/,
    
    # Slack tokens (bot, app, user, etc.)
    qr/xox[baprs]-[0-9]{10,13}-[0-9]{10,13}-[a-zA-Z0-9]{24}/,
    qr/xoxe\.xox[bp]-1-[a-zA-Z0-9]{60}/,
    
    # Slack webhooks
    qr|https?://hooks\.slack\.com/services/T[A-Z0-9]{8}/B[A-Z0-9]{8}/[a-zA-Z0-9]{24}|,
    
    # Discord tokens and webhooks
    qr/[MN][A-Za-z\d]{23,27}\.[A-Za-z\d\-_]{6}\.[A-Za-z\d\-_]{27,40}/,
    qr|https?://discord(?:app)?\.com/api/webhooks/\d+/[a-zA-Z0-9_-]+|,
    
    # Twilio Account SID and Auth Token
    qr/AC[a-f0-9]{32}/i,
    qr/SK[a-f0-9]{32}/i,
    
    # Generic key=value patterns for common secret names
    qr/(?i)(?:api[_-]?key|secret[_-]?key|access[_-]?token|auth[_-]?token|private[_-]?key)\s*[:=]\s*["']?[a-zA-Z0-9_\-\.]{12}["']?/,
);

# Authentication tokens - Often needed for API work
my @TOKEN_PATTERNS = (
    # JWT tokens (3 base64 segments)
    qr/eyJ[a-zA-Z0-9_-]+\.eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+/,
    
    # Bearer tokens in headers
    qr/(?i)Bearer\s+[a-zA-Z0-9_\-\.]{20,256}/,
    
    # Authorization: Basic header (base64 encoded user:pass)
    qr/(?i)Authorization:\s*Basic\s+[A-Za-z0-9+\/]{20}={0,2}/,
);

# Level to category mapping
my %LEVEL_CATEGORIES = (
    strict => ['pii', 'crypto', 'api_keys', 'tokens'],
    standard => ['pii', 'crypto', 'api_keys', 'tokens'],
    api_permissive => ['pii', 'crypto'],  # Allow API keys and tokens
    pii => ['pii'],  # Only PII
    off => [],  # Nothing
);

=head2 new

Create a new SecretRedactor instance.

    my $redactor = CLIO::Security::SecretRedactor->new(
        debug => 1,              # Enable debug output
        redaction_text => '***', # Custom redaction text (default: [REDACTED])
        level => 'standard',     # Default redaction level
    );

=cut

sub new {
    my ($class, %args) = @_;
    
    my $level = $args{level} // DEFAULT_REDACT_LEVEL;
    $level = DEFAULT_REDACT_LEVEL unless $VALID_LEVELS{$level};
    
    my $self = {
        debug           => $args{debug} // 0,
        redaction_text  => $args{redaction_text} // '[REDACTED]',
        whitelist       => { %WHITELIST },
        level           => $level,
        # Categorized patterns
        pii_patterns    => \@PII_PATTERNS,
        crypto_patterns => \@CRYPTO_PATTERNS,
        api_key_patterns => \@API_KEY_PATTERNS,
        token_patterns  => \@TOKEN_PATTERNS,
    };
    
    bless $self, $class;
    return $self;
}

=head2 get_redactor

Get the singleton redactor instance.

    my $redactor = get_redactor();

=cut

sub get_redactor {
    unless ($_instance) {
        $_instance = __PACKAGE__->new();
    }
    return $_instance;
}

=head2 set_level

Set the redaction level.

    $redactor->set_level('api_permissive');

Valid levels: strict, standard, api_permissive, pii, off

=cut

sub set_level {
    my ($self, $level) = @_;
    
    if ($VALID_LEVELS{$level}) {
        $self->{level} = $level;
        log_debug('SecretRedactor', "Level set to: $level");
        return 1;
    }
    return 0;
}

=head2 get_level

Get the current redaction level.

    my $level = $redactor->get_level();

=cut

sub get_level {
    my ($self) = @_;
    return $self->{level};
}

=head2 level_redacts_api_keys

Arguments: $level (string)
Returns: 1 if that level's policy redacts API keys and tokens, else 0.

    my $scrub = CLIO::Security::SecretRedactor->level_redacts_api_keys($level);

Lets a caller strengthen its handling of credentials without inventing a
second, drifting copy of the level table. A literal scrub driven by this
answer enforces the same policy the level already states - it just matches
exact values instead of shapes. Callers that hardcode a level instead will
silently break C<api_permissive>, whose entire purpose is letting the agent
work with API keys.

C<off> and C<pii> return 0: C<off> is an explicit opt-out, and C<pii>
never claimed to cover credentials.

=cut

sub level_redacts_api_keys {
    my ($class, $level) = @_;
    return 0 unless defined $level && $VALID_LEVELS{$level};
    my $categories = $LEVEL_CATEGORIES{$level} // [];
    return (grep { $_ eq 'api_keys' } @$categories) ? 1 : 0;
}

=head2 get_valid_levels

Get list of valid redaction levels.

    my @levels = CLIO::Security::SecretRedactor->get_valid_levels();

=cut

sub get_valid_levels {
    return sort keys %VALID_LEVELS;
}

=head2 _get_patterns_for_level

Internal: Get the patterns to apply for a given level.

=cut

sub _get_patterns_for_level {
    my ($self, $level) = @_;
    
    $level //= $self->{level};
    $level = 'pii' unless $VALID_LEVELS{$level};
    
    my @patterns;
    my $categories = $LEVEL_CATEGORIES{$level} // [];
    
    for my $cat (@$categories) {
        if ($cat eq 'pii') {
            push @patterns, @{$self->{pii_patterns}};
        } elsif ($cat eq 'crypto') {
            push @patterns, @{$self->{crypto_patterns}};
        } elsif ($cat eq 'api_keys') {
            push @patterns, @{$self->{api_key_patterns}};
        } elsif ($cat eq 'tokens') {
            push @patterns, @{$self->{token_patterns}};
        }
    }
    
    return @patterns;
}

=head2 redact

Redact secrets and PII from text. Functional interface.

    my $safe = redact($text);
    my $safe = redact($text, level => 'strict');
    my $safe = redact($text, redaction_text => '***');

=cut

sub redact {
    my ($text, %opts) = @_;
    
    return '' unless defined $text && length($text);
    
    my $redactor = get_redactor();
    return $redactor->redact_text($text, %opts);
}

=head2 redact_known_secrets

Arguments: $text (string), secrets => { label => value, ... }, plus
optionally C<min_length> (default L</MIN_SECRET_LENGTH>) and
C<redaction_text> (default C<[REDACTED:label]>).
Returns: $text with every exact occurrence of every supplied value
replaced. Also returns the number of substitutions made in list context.

    my $safe = redact_known_secrets($out, secrets => {
        openrouter => $config->get_provider_key('openrouter'),
    });
    my ($safe, $hits) = redact_known_secrets($out, secrets => \%pairs);

Literal substitution rather than pattern matching. The pattern approach
in L</redact> can only catch key shapes someone has already described,
and vendors change shapes; a configured value is known exactly, so
matching it exactly cannot miss. This is what makes a value safe even
when it does not look like a key.

Two properties matter for correctness:

=over 4

=item * Values shorter than C<min_length> are skipped. A configured value
of four characters is also a plausible port number, so substituting it
would corrupt ordinary tool output. See L</MIN_SECRET_LENGTH>.

=item * Substitution runs longest value first. Where one configured value
is a substring of another, the longer one has to go first or its tail
survives inside the shorter one's replacement.

=back

Whitespace-only and empty values are skipped for the same reason a short
one is. The comparison is exact and case-sensitive: credentials are.

An undef C<$text> is returned as undef rather than as an empty string.
Callers such as the tool executor branch on C<defined> to distinguish "no
output" from "empty output", and inventing a string here would collapse
that distinction. This differs from L</redact>, which returns C<''>.

This function does not consult configuration and does not apply level
policy - it substitutes only what the caller hands it. Deciding which
values qualify, and when, belongs to the caller.

=cut

sub redact_known_secrets {
    my ($text, %opts) = @_;
    return wantarray ? ($text, 0) : $text
        unless defined $text && length $text;

    my $secrets = $opts{secrets};
    return wantarray ? ($text, 0) : $text
        unless ref $secrets eq 'HASH' && %$secrets;

    my $min     = $opts{min_length} // MIN_SECRET_LENGTH;
    my $default = $opts{redaction_text};

    # Longest first so a value contained in another does not leave a tail.
    my @pairs;
    for my $label (keys %$secrets) {
        my $value = $secrets->{$label};
        next unless defined $value && length $value;
        next if $value =~ /\A\s*\z/;
        next if length($value) < $min;
        push @pairs, [ $label, $value ];
    }
    @pairs = sort { length($b->[1]) <=> length($a->[1]) } @pairs;

    my $hits = 0;
    my $result = $text;
    for my $pair (@pairs) {
        my ($label, $value) = @$pair;
        my $token = $default // "[REDACTED:$label]";
        # \Q...\E: the value is data, not a pattern. A key containing a
        # metacharacter must match itself, not compile.
        my $n = ($result =~ s/\Q$value\E/$token/g);
        $hits += $n || 0;
    }

    return wantarray ? ($result, $hits) : $result;
}

=head2 find_known_secrets

Arguments: $text (string), secrets => { label => value, ... }, plus
optionally C<min_length> (default L</MIN_SECRET_LENGTH>).
Returns: List of labels whose value occurs in $text, no repeats. Empty
list when nothing matches.

    my @leaking = find_known_secrets($body, secrets => \%configured);

The detection counterpart to L</redact_known_secrets>: same value rules
(short and whitespace-only values ignored), but it reports rather than
rewrites. Used where substitution would be wrong because the text is
already assembled and about to be sent - silently editing a request the
caller constructed would produce a payload that does not match what the
caller intended to send, and the caller would never know.

Ordering is by descending value length, so a report names the most
specific label rather than a short value that happens to sit inside it.

=cut

sub find_known_secrets {
    my ($text, %opts) = @_;
    return () unless defined $text && length $text;

    my $secrets = $opts{secrets};
    return () unless ref $secrets eq 'HASH' && %$secrets;

    my $min = $opts{min_length} // MIN_SECRET_LENGTH;

    my @found;
    my %seen;
    for my $pair (sort { length($b->[1]) <=> length($a->[1]) }
        grep { defined $_->[1] && length $_->[1] && $_->[1] !~ /\A\s*\z/ }
        map { [ $_, $secrets->{$_} ] } keys %$secrets) {
        my ($label, $value) = @$pair;
        next if length($value) < $min;
        next if $seen{$label}++;
        push @found, $label if index($text, $value) >= 0;
    }

    return @found;
}

=head2 redact_text

Object method to redact text.

    my $safe = $redactor->redact_text($text);
    my $safe = $redactor->redact_text($text, level => 'strict');

=cut

sub redact_text {
    my ($self, $text, %opts) = @_;
    
    return '' unless defined $text && length($text);
    
    my $redaction = $opts{redaction_text} // $self->{redaction_text};
    my $level = $opts{level} // $self->{level};
    
    # Early return for 'off' level
    return $text if $level eq 'off';
    
    my $result = $text;
    my @patterns = $self->_get_patterns_for_level($level);
    
    # Apply each pattern.  We use the /e modifier so the replacement is
    # evaluated per-match, allowing a whitelist check per individual match.
    # Whitelisted values (added via add_whitelist) are returned unchanged;
    # everything else is replaced with the redaction token.
    for my $pattern (@patterns) {
        $result =~ s/($pattern)/
            my $matched = $1;
            if (exists $self->{whitelist}{lc($matched)}) {
                $matched;               # Whitelisted — keep as-is
            } else {
                $redaction;             # Not whitelisted — redact
            }
        /ge;
    }
    
    return $result;
}

=head2 redact_any

Redact secrets from any data structure (hash, array, scalar).
Useful for tool results that may contain nested structures.

    my $safe_result = redact_any($data);
    my $safe_result = redact_any($data, level => 'strict');

=cut

sub redact_any {
    my ($data, %opts) = @_;
    
    return $data unless defined $data;
    
    my $redactor = get_redactor();
    return $redactor->_redact_recursive($data, %opts);
}

sub _redact_recursive {
    my ($self, $data, %opts) = @_;
    
    return $data unless defined $data;
    
    my $ref = ref($data);
    
    if (!$ref) {
        # Scalar - redact if it's a string
        return $self->redact_text($data, %opts);
    }
    elsif ($ref eq 'HASH') {
        my %result;
        for my $key (keys %$data) {
            $result{$key} = $self->_redact_recursive($data->{$key}, %opts);
        }
        return \%result;
    }
    elsif ($ref eq 'ARRAY') {
        return [ map { $self->_redact_recursive($_, %opts) } @$data ];
    }
    elsif ($ref eq 'SCALAR') {
        my $value = $self->redact_text($$data, %opts);
        return \$value;
    }
    else {
        # Other ref types (blessed objects, etc.) - return as-is
        return $data;
    }
}

=head2 add_pattern

Add a custom regex pattern to a specific category.

    $redactor->add_pattern('pii', qr/my_custom_pii_pattern/);
    $redactor->add_pattern('api_keys', qr/my_company_key_[a-z0-9]+/);

Valid categories: pii, crypto, api_keys, tokens

=cut

sub add_pattern {
    my ($self, $category, $pattern) = @_;
    
    my $key = $category . '_patterns';
    if (exists $self->{$key}) {
        push @{$self->{$key}}, $pattern;
        log_debug('SecretRedactor', "Added pattern to $category");
        return 1;
    }
    return 0;
}

=head2 add_whitelist

Add a value to the whitelist (won't be redacted).

    $redactor->add_whitelist('my_safe_token');

=cut

sub add_whitelist {
    my ($self, $value) = @_;
    
    $self->{whitelist}{lc($value)} = 1;
}

=head2 pattern_count

Return the number of patterns being checked for the current level.

=cut

sub pattern_count {
    my ($self, $level) = @_;
    my @patterns = $self->_get_patterns_for_level($level);
    return scalar @patterns;
}

=head2 total_pattern_count

Return the total number of patterns across all categories.

=cut

sub total_pattern_count {
    my ($self) = @_;
    return scalar(@{$self->{pii_patterns}}) + 
           scalar(@{$self->{crypto_patterns}}) +
           scalar(@{$self->{api_key_patterns}}) +
           scalar(@{$self->{token_patterns}});
}

=head2 redact_structure

Arguments: $data (any reference), secrets => { label => value, ... },
optionally C<min_length> (default L</MIN_SECRET_LENGTH>) and
C<skip_keys> => { key => 1, ... }.
Returns: number of substitutions performed. The structure is modified in
place.

    my $hits = redact_structure($state->{history}, secrets => \%configured);

The same substitution as L</redact_known_secrets>, applied to every string
leaf of a nested structure rather than to one string. Exists so a resolved
condition can be applied to stored data - a session transcript holding a
credential in a tool result that has already been written to disk - without
the caller open-coding a walk over arrays, hashes, and scalar refs.

C<skip_keys> names hash keys whose entire subtree is left alone. Use it for
containers that hold the credentials themselves: rewriting those destroys
the configuration the process needs in order to run. Every other string is
in scope, so a container the caller did not think of is still covered.

Keys are never rewritten, only values. A credential pasted into a hash key
is not reachable by this function.

=cut

sub redact_structure {
    my ($data, %opts) = @_;

    my $secrets = $opts{secrets};
    return 0 unless ref $secrets eq 'HASH' && %$secrets;
    return 0 unless ref $data;

    my %skip = %{ $opts{skip_keys} || {} };
    my $min  = $opts{min_length} // MIN_SECRET_LENGTH;

    # Qualifying values, longest first so a value contained in another does
    # not leave a tail. Mirrors redact_known_secrets.
    my @pairs;
    for my $label (keys %$secrets) {
        my $value = $secrets->{$label};
        next unless defined $value && length $value;
        next if $value =~ /\A\s*\z/;
        next if length($value) < $min;
        push @pairs, [ $label, $value ];
    }
    return 0 unless @pairs;
    @pairs = sort { length($b->[1]) <=> length($a->[1]) } @pairs;

    my $hits = 0;

    my $walk;
    $walk = sub {
        my ($node) = @_;

        my $type = ref $node;

        if ($type eq 'HASH') {
            for my $key (keys %$node) {
                next if $skip{$key};
                my $value = $node->{$key};
                if (ref $value) {
                    $walk->($value);
                } elsif (defined $value) {
                    my $changed = 0;
                    for my $pair (@pairs) {
                        my ($label, $secret) = @$pair;
                        my $n = ($value =~ s/\Q$secret\E/[REDACTED:$label]/g);
                        if ($n) {
                            $hits += $n;
                            $changed = 1;
                        }
                    }
                    $node->{$key} = $value if $changed;
                }
            }
        } elsif ($type eq 'ARRAY') {
            for my $i (0 .. $#$node) {
                my $value = $node->[$i];
                if (ref $value) {
                    $walk->($value);
                } elsif (defined $value) {
                    my $changed = 0;
                    for my $pair (@pairs) {
                        my ($label, $secret) = @$pair;
                        my $n = ($value =~ s/\Q$secret\E/[REDACTED:$label]/g);
                        if ($n) {
                            $hits += $n;
                            $changed = 1;
                        }
                    }
                    $node->[$i] = $value if $changed;
                }
            }
        } elsif ($type eq 'SCALAR') {
            my $value = $$node;
            if (defined $value) {
                my $changed = 0;
                for my $pair (@pairs) {
                    my ($label, $secret) = @$pair;
                    my $n = ($value =~ s/\Q$secret\E/[REDACTED:$label]/g);
                    if ($n) {
                        $hits += $n;
                        $changed = 1;
                    }
                }
                $$node = $value if $changed;
            }
        }

        return;
    };

    $walk->($data);
    return $hits;
}

1;

=head1 SECURITY NOTES

This module provides defense-in-depth but is NOT a replacement for:
- Proper secret management (use vaults, env vars)
- Access controls on sensitive data
- Code review for secret handling

False negatives are possible - new secret formats may not be caught.
False positives are minimized via whitelist, but some legitimate text
may be redacted (e.g., test data that looks like secrets).

=head1 REDACTION LEVEL GUIDANCE

=over 4

=item B<strict/standard> - Use for most scenarios. Maximum protection.

=item B<api_permissive> - Use when agent needs to work with API keys (e.g., setting up integrations).
PII and crypto credentials are still protected.

=item B<pii> - Default. Protects personal information. API keys allowed.
Good balance for development work where API key usage is common.

=item B<off> - Use only when absolutely necessary and you understand the risks.

=back

=head1 AUTHOR

CLIO Project

=head1 LICENSE

GPL-3.0-only

=cut

1;
