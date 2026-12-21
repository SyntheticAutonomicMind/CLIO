# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::ModelDataLoader;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Util::JSON qw(decode_json safe_decode_json);

=head1 NAME

CLIO::Core::ModelDataLoader - Load and cache the collected model-family heuristics

=head1 DESCRIPTION

Loads lib/CLIO/Core/model-data/heuristics.json: family-name patterns that
describe the capabilities a model family has when the provider's API does not
report them. This is the only collected model data CLIO keeps. Everything the
API reports is authoritative; the heuristics fill the gaps.

The pattern set is intentionally family-level and small. It is not a model
database and does not enumerate model generations: if a provider starts
reporting a field, the pattern for that field stops mattering.

=head1 SYNOPSIS

    use CLIO::Core::ModelDataLoader;

    my $loader = CLIO::Core::ModelDataLoader->new(debug => 1);

    # Match heuristics for a model the API did not describe
    my $caps = $loader->match_heuristics('unknown-model-name');

=cut

=head2 new

Create a new ModelDataLoader.

Arguments:
- debug: Enable debug output (optional, default: 0)
- data_dir: Directory containing JSON files (optional, default: from ConfigPath)

=cut

sub new {
    my ($class, %args) = @_;

    my $data_dir = $args{data_dir};
    if (!$data_dir) {
        # Default to the installed module directory
        use File::Spec;
        use File::Basename;
        my $module_dir = File::Basename::dirname(__FILE__);
        $data_dir = File::Spec->catdir($module_dir, 'model-data');
        $data_dir = "/home/deck/repositories/CLIO/lib/CLIO/Core/model-data" unless -d $data_dir;
    }

    my $self = {
        debug       => $args{debug} || 0,
        data_dir    => $data_dir,
        _cache      => {},
        _loaded     => 0,
    };

    bless $self, $class;
    return $self;
}

=head2 _ensure_loaded

Load all JSON files if not already loaded.

=cut

sub _ensure_loaded {
    my ($self) = @_;
    return if $self->{_loaded};

    $self->_load_heuristics();

    $self->{_loaded} = 1;
    log_debug('ModelDataLoader', "Loaded model heuristics from $self->{data_dir}");
}

=head2 _load_file

Load a single JSON file with error handling.

=cut

sub _load_file {
    my ($self, $filename) = @_;

    my $path = "$self->{data_dir}/$filename";
    unless (-f $path) {
        log_debug('ModelDataLoader', "JSON file not found: $path");
        return {};
    }

    # Read as raw bytes: safe_decode_json expects UTF-8 bytes.
    open my $fh, '<:raw', $path or do {
        log_debug('ModelDataLoader', "Cannot read $path: $!");
        return {};
    };

    my $content = do { local $/; <$fh> };
    close $fh;

    my $data = safe_decode_json($content);
    if ($@ || !$data) {
        log_debug('ModelDataLoader', "Failed to parse $path: $@");
        return {};
    }

    return $data;
}

# Current schema version of the model-data JSON files. Bump when the on-disk
# format changes incompatibly - older files will croak with a clear error
# pointing the user at the upgrade path.
our $SUPPORTED_DATA_VERSION = 3;

sub _check_data_version {
    my ($data, $filename) = @_;

    my $version = $data->{version};
    return unless defined $version;  # No version field - legacy file.

    if ($version > $SUPPORTED_DATA_VERSION) {
        croak "ModelDataLoader: $filename has version $version, " .
              "but this build of CLIO only supports up to version $SUPPORTED_DATA_VERSION. " .
              "The model-data JSON schema has changed incompatibly. " .
              "Please update CLIO or downgrade the data file.";
    }
}

=head2 _load_heuristics

Load heuristics.json with family pattern fallback rules.

=cut

sub _load_heuristics {
    my ($self) = @_;
    my $data = $self->_load_file('heuristics.json');
    $self->{_cache}{heuristics_patterns} = $data->{patterns} || [];
    $self->{_cache}{heuristics_prefix_strip} = $data->{prefix_strip} || [];
    $self->{_cache}{heuristics_quantization_strip} = $data->{quantization_suffix_strip} || '';
    _check_data_version($data, 'heuristics.json');
}

=head2 match_heuristics

Match a model name against heuristic patterns.

Arguments:
- $model: Model identifier to match

Returns:
- Hashref with inferred capabilities, or undef if no pattern matches

=cut

sub match_heuristics {
    my ($self, $model) = @_;
    return undef unless $model;
    
    $self->_ensure_loaded();
    
    # Normalize the model name
    my $normalized = $model;
    $normalized =~ s{^\Q$_\E/}{} for @{$self->{_cache}{heuristics_prefix_strip}};
    $normalized =~ s{$self->{_cache}{heuristics_quantization_strip}}{}i 
        if $self->{_cache}{heuristics_quantization_strip};
    
    my $best_match = undef;
    my $best_priority = -1;
    
    for my $pattern (@{$self->{_cache}{heuristics_patterns}}) {
        if ($normalized =~ /$pattern->{pattern}/i) {
            if ($pattern->{priority} > $best_priority) {
                $best_priority = $pattern->{priority};
                $best_match = $pattern->{capabilities};
            }
        }
    }
    
    if ($best_match) {
        log_debug('ModelDataLoader', "Heuristic match for $model: " . ($best_match->{reasoning_mode} // 'none') . " (priority $best_priority)");
        return $best_match;
    }
    
    return undef;
}

=head2 reload

Force reload all JSON files (clears cache and reloads).

=cut

sub reload {
    my ($self) = @_;
    $self->{_cache} = {};
    $self->{_loaded} = 0;
    $self->_ensure_loaded();
}

1;

=head1 SEE ALSO

L<CLIO::Core::ModelCapabilitiesManager>, L<CLIO::Core::Defaults>

=cut