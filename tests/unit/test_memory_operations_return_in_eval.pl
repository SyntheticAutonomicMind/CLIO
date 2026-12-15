#!/usr/bin/env perl
# Test: MemoryOperations methods properly return error_result (not undef)
# when the return path would have been caught by eval.
#
# Root cause: In Perl 5.42, `return` inside `eval { }` returns from the eval
# block, not from the enclosing subroutine. If code does:
#   my $result;
#   eval { return $self->error_result(...) unless $cond; ... $result = ...; };
#   return $result;
# The error_result is returned from the eval (discarded), $result stays undef,
# and `return $result` returns undef to the caller. ToolExecutor sees "undefined"
# and reports "Tool returned invalid result".
#
# This test verifies that after the fix, all code paths properly return a
# hashref (success or error result) instead of undef.

use strict;
use warnings;
use Test::More;
use File::Temp;
use File::Spec;
use Cwd;

use lib 'lib';
use CLIO::Tools::MemoryOperations;
use CLIO::Session::State;
use CLIO::Session::Manager;
use CLIO::Util::JSON qw(encode_json);
use CLIO::Util::PathResolver;

my $tool = CLIO::Tools::MemoryOperations->new();

# Session memory resolves under the config directory, so a temporary one keeps
# the mock sessions out of the real store.
my $config_tmp = File::Temp->newdir(CLEANUP => 1);
$ENV{CLIO_CONFIG_DIR} = $config_tmp->dirname;
{
    no warnings 'once';
    $CLIO::Util::PathResolver::CONFIG_DIR            = undef;
    $CLIO::Util::PathResolver::PROJECT_DATA_DIR      = undef;
    $CLIO::Util::PathResolver::PROJECT_UUID          = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_ROOT = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_CWD  = undef;
}
CLIO::Util::PathResolver::init();

# ─── Helper: create mock session with empty goals ─────────────────────
sub make_mock_session {
    my $id = shift // "test";
    my $state = CLIO::Session::State->new(session_id => $id);
    $state->{session_goals} = [];
    return bless { state => $state, session_id => $id }, "CLIO::Session::Manager";
}

# ─── 1. retrieve: empty state goals + nonexistent file ────────────────
{
    my $session = make_mock_session("retrieve-empty");
    my $params = {
        operation => "retrieve",
        key       => "session_goals",
    };
    my $context = { session => $session };

    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', 'retrieve returns HASH when goals empty + file missing');
    ok($result->{success} == 0, 'retrieve returns error result (success=0)');
    like($result->{error}, qr/Memory not found/, 'retrieve error mentions "Memory not found"');
}

# ─── 2. retrieve: no session context ──────────────────────────────────
{
    my $params = {
        operation => "retrieve",
        key       => "nonexistent_key",
    };
    my $context = {};

    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', 'retrieve returns HASH when no session');
    ok($result->{success} == 0, 'retrieve returns error result without session');
}

# ─── 3. retrieve: success path still works ────────────────────────────
{
    my $session = make_mock_session("retrieve-success");
    my $mem_dir = CLIO::Util::PathResolver::get_session_memory_dir($session->id);
    # Resolving a path must not write, so the test creates the store
    # directory the way memory_store does.
    require File::Path;
    File::Path::make_path($mem_dir, { mode => 0700 });
    my $file = File::Spec->catfile($mem_dir, 'mykey.json');
    open my $fh, '>:utf8', $file or die "Cannot write $file: $!";
    print $fh encode_json({ key => 'mykey', content => 'hello world', timestamp => time() });
    close $fh;

    my $params = {
        operation => "retrieve",
        key       => "mykey",
    };
    my $context = { session => $session };

    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', 'retrieve returns HASH on success');
    ok($result->{success} == 1, 'retrieve success result');
    like($result->{output}, qr/hello world/, 'retrieve returns correct content');
}

# ─── 4. list (list_memories): a session with nothing stored ───────────
{
    my $session = make_mock_session("list-empty");
    my $params = {
        operation => "list",
    };
    my $context = { session => $session };

    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', 'list returns HASH for an empty session');
    ok($result->{success} == 1, 'list succeeds for an empty session');
    is_deeply($result->{output}, [], 'list returns no keys');
}

# ─── 5. delete: nonexistent file ──────────────────────────────────────
{
    my $session = make_mock_session("delete-empty");
    my $params = {
        operation => "delete",
        key       => "nonexistent_to_delete",
    };
    my $context = { session => $session };

    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', 'delete returns HASH when file missing');
    ok($result->{success} == 0, 'delete returns error result');
    like($result->{error}, qr/Memory not found/, 'delete error mentions Memory not found');
}

# ─── 6. recall_sessions: empty sessions dir ─────────────────────
# With the centralized project data directory (~/.clio/projects/<uuid>/sessions/),
# get_sessions_dir() always creates the directory. So an empty sessions
# dir is the normal "no sessions yet" case. We verify recall_sessions
# handles this gracefully (returns empty results, not a crash).
{
    my $tmpdir = File::Temp->newdir();
    my $orig_cwd = Cwd::getcwd();
    chdir $tmpdir->dirname or die "Cannot chdir to $tmpdir: $!";

    # Isolate config so project data goes in the temp dir
    local $ENV{CLIO_CONFIG_DIR} = $tmpdir->dirname;
    # Clear cached PathResolver state for test isolation
    local $CLIO::Util::PathResolver::PROJECT_DATA_DIR = undef;
    local $CLIO::Util::PathResolver::PROJECT_UUID = undef;

    my $params = {
        operation => "recall_sessions",
        query     => "some query",
    };
    my $context = {};

    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', 'recall_sessions returns HASH with empty sessions dir');
    ok(defined $result, 'recall_sessions does not crash on empty sessions dir');

    chdir $orig_cwd or die "Cannot chdir back to $orig_cwd: $!";
}

# ─── 7. LTM methods: no LTM in context ────────────────────────────────
for my $method (qw(add_discovery add_solution add_pattern update_ltm prune_ltm ltm_stats add_corroboration)) {
    my $params;
    if ($method eq 'add_discovery') {
        $params = { operation => $method, fact => "test fact" };
    } elsif ($method eq 'add_solution') {
        $params = { operation => $method, error => "test error", solution => "test solution" };
    } elsif ($method eq 'add_pattern') {
        $params = { operation => $method, pattern => "test pattern" };
    } elsif ($method eq 'update_ltm') {
        $params = { operation => $method, search_text => "old", replacement => "new" };
    } elsif ($method eq 'prune_ltm') {
        $params = { operation => $method };
    } elsif ($method eq 'ltm_stats') {
        $params = { operation => $method };
    } elsif ($method eq 'add_corroboration') {
        $params = { operation => $method, search_text => "some text" };
    }

    my $context = {};  # No LTM in context
    my $result = $tool->execute($params, $context);
    ok(ref($result) eq 'HASH', "$method returns HASH when LTM not available");
    ok($result->{success} == 0, "$method returns error result");
    like($result->{error}, qr/LTM not available/, "$method error mentions LTM not available");
}

done_testing();
