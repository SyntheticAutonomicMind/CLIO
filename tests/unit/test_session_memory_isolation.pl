#!/usr/bin/env perl

# Session memory is per-session, not per-project.
#
# Problem: the key-value store behind the memory_* tools lived in the project
# data directory, one directory shared by every session in that project. A
# session starting fresh could list, read, search, and delete keys another
# session had written, and the session_goals file fallback handed it whichever
# goals another session had left there. Two sessions in the same project
# contaminated each other's context - one session's working state surfaced in
# the other's prompt, in both directions.
#
# This pins the contract: the store is keyed by session id, no memory
# operation crosses that boundary, and a leftover project-level file does not
# satisfy a session that has no entry of its own.

use strict;
use warnings;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(getcwd);
use Test::More;

my $root    = tempdir(CLEANUP => 1);
my $project = File::Spec->catdir($root, 'project');
make_path(File::Spec->catdir($project, '.clio'));
my $config  = File::Spec->catdir($root, 'config');

my $orig_cwd = getcwd();
END { chdir $orig_cwd if defined $orig_cwd }
chdir $project or die "chdir $project: $!";

# Isolate the run: an explicit config dir, and a project root that is the
# temporary directory rather than whatever checkout the test was started in.
$ENV{CLIO_CONFIG_DIR} = $config;
delete $ENV{CLIO_HOME};

{
    no warnings 'once';
    $CLIO::Util::PathResolver::BASE_DIR              = undef;
    $CLIO::Util::PathResolver::CONFIG_DIR            = undef;
    $CLIO::Util::PathResolver::PROJECT_DATA_DIR      = undef;
    $CLIO::Util::PathResolver::PROJECT_UUID          = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_ROOT = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_CWD  = undef;
}

require CLIO::Util::PathResolver;
CLIO::Util::PathResolver::init();

require CLIO::Util::JSON;
require CLIO::Session::State;
require CLIO::Session::Manager;
require CLIO::Tools::MemoryOperations;

my $tool = CLIO::Tools::MemoryOperations->new();

sub make_session {
    my ($id) = @_;
    my $state = CLIO::Session::State->new(session_id => $id);
    $state->{session_goals} = [];
    return bless { state => $state, session_id => $id }, 'CLIO::Session::Manager';
}

my $id_a = 'aaaaaaaa-1111-4111-8111-111111111111';
my $id_b = 'bbbbbbbb-2222-4222-8222-222222222222';
my $sess_a = make_session($id_a);
my $sess_b = make_session($id_b);

sub ctx { return { session => $_[0] } }

# ---------------------------------------------------------------- layout ----

note 'storage is keyed by session id';

my $dir_a = CLIO::Util::PathResolver::get_session_memory_dir($id_a);
my $dir_b = CLIO::Util::PathResolver::get_session_memory_dir($id_b);

isnt($dir_a, $dir_b, 'two sessions resolve to different memory directories');
like($dir_a, qr{/sessions/\Q$id_a\E/memory\z}, 'directory sits beside the session it belongs to');
like($dir_b, qr{/sessions/\Q$id_b\E/memory\z}, 'and likewise for the other session');
ok(!-e $dir_a && !-e $dir_b,
    'resolving a store path has no write side effect');
ok(!-e File::Spec->catfile($dir_a, $id_b), 'one session directory cannot contain the other');

my $project_memory = CLIO::Util::PathResolver::get_project_memory_dir();
ok(!-d $dir_a || $dir_a ne $project_memory, 'session directory is not the project directory');

# ------------------------------------------------------------ one store ----

note 'what one session stores, another cannot reach';

my $stored = $tool->store(
    { key => 'shared_name', content => 'belongs to session A' },
    ctx($sess_a),
);
ok($stored->{success}, 'session A stores a key');
like($stored->{path} // '', qr{\A\Q$dir_a\E}, 'entry lands in session A directory');
ok(!-e File::Spec->catfile($project_memory, 'shared_name.json'),
    'nothing is written to the project-level directory');

my $got = $tool->retrieve({ key => 'shared_name' }, ctx($sess_a));
ok($got->{success}, 'session A reads its own key back');
is($got->{output}, 'belongs to session A', 'content round-trips');

my $foreign = $tool->retrieve({ key => 'shared_name' }, ctx($sess_b));
ok(!$foreign->{success}, 'session B cannot retrieve the key');
like($foreign->{error} // '', qr/Memory not found/, 'B is told the key does not exist');

my $listed = $tool->list_memories({}, ctx($sess_b));
ok($listed->{success}, 'session B can list its own memory');
is_deeply($listed->{output}, [], 'B list is empty, not session A keys');

my $found = $tool->search({ query => 'belongs to session A' }, ctx($sess_b));
ok($found->{success}, 'session B can search its own memory');
is(scalar @{ $found->{output} || [] }, 0, 'search does not match another session entry');

my $deleted = $tool->delete({ key => 'shared_name' }, ctx($sess_b));
ok(!$deleted->{success}, 'session B cannot delete a key it does not own');
ok($tool->retrieve({ key => 'shared_name' }, ctx($sess_a))->{success},
    'session A entry survived the attempt');

# ------------------------------------------------------------ redirect ----

note 'the store location cannot be redirected through arguments';

# memory_dir is not a parameter of this tool. Honoring one would put the
# boundary back in the caller's hands: another session's store, or the config
# directory itself, where key "config" would overwrite config.json.
my $redirected = $tool->store(
    { key => 'planted', content => 'redirected', memory_dir => $dir_a },
    ctx($sess_b),
);
ok($redirected->{success}, 'store succeeds with a directory argument present');
like($redirected->{path} // '', qr{\A\Q$dir_b\E},
    'the entry lands in the caller session directory, not the named one');
ok(!-e File::Spec->catfile($dir_a, 'planted.json'),
    'nothing appears in the other session directory');

my $config_dir = CLIO::Util::PathResolver::get_config_dir();
$tool->store(
    { key => 'config', content => '{"overwritten":true}', memory_dir => $config_dir },
    ctx($sess_b),
);
ok(!-e File::Spec->catfile($config_dir, 'config.json'),
    'the config directory cannot be used as a store location');

# ---------------------------------------------------------- session goals ----

note 'session goals never cross the session boundary';

my $goals_json = '[{"id":1,"title":"A only","description":"x","status":"active","created_at":"2026-01-01T00:00:00Z"}]';
my $stored_goals = $tool->store(
    { key => 'session_goals', content => $goals_json },
    ctx($sess_a),
);
ok($stored_goals->{success}, 'session A stores its goals');

my $own_goals = $tool->retrieve({ key => 'session_goals' }, ctx($sess_a));
ok($own_goals->{success}, 'session A reads its own goals');
is_deeply(
    CLIO::Util::JSON::decode_json($own_goals->{output} // 'null'),
    CLIO::Util::JSON::decode_json($goals_json),
    'goals round-trip untouched',
);

my $other_goals = $tool->retrieve({ key => 'session_goals' }, ctx($sess_b));
ok(!$other_goals->{success}, 'session B does not inherit session A goals');
like($other_goals->{error} // '', qr/Memory not found/,
    'session B is told it has no goals rather than shown someone else\'s');

# A leftover file in the old project-level location must not satisfy a session
# that has no goals of its own. That fallback was how a fresh session came up
# holding another session's working state.
{
    open my $fh, '>:encoding(UTF-8)', File::Spec->catfile($project_memory, 'session_goals.json')
        or die "write legacy goals: $!";
    print $fh CLIO::Util::JSON::encode_json(
        { key => 'session_goals', content => 'left by an older session', timestamp => time() },
    );
    close $fh;

    my $legacy = $tool->retrieve({ key => 'session_goals' }, ctx($sess_b));
    ok(!$legacy->{success}, 'a legacy project-level goals file is not served to a session');
    unlike($legacy->{output} // '', qr/left by an older session/,
        'the other session\'s goals are not returned');
}

# ------------------------------------------------------------ no session ----

note 'a call with no session has no session memory';

my $anonymous = $tool->store({ key => 'orphan', content => 'no session' }, {});
ok(!$anonymous->{success}, 'store without a session fails');
like($anonymous->{error} // '', qr/session memory is per-session/i,
    'the error says why instead of writing to a shared directory');

my $anonymous_read = $tool->retrieve({ key => 'shared_name' }, {});
ok(!$anonymous_read->{success}, 'retrieve without a session fails');

# ---------------------------------------------------- progress checkpoint ----

note 'the progress checkpoint belongs to the session that wrote it';

{
    my $loaded = eval { require CLIO::Core::WorkflowOrchestrator; 1 };
    if (!$loaded) {
        fail("cannot load WorkflowOrchestrator: $@");
    }
    else {
        CLIO::Core::WorkflowOrchestrator::_checkpoint_session_progress(
            undef, $sess_a, [], 7, [],
        );

        my $snapshot = File::Spec->catfile($dir_a, 'session_progress.json');
        ok(-f $snapshot, 'checkpoint written into session A directory');

        my $raw = do {
            open my $fh, '<:encoding(UTF-8)', $snapshot or die "read snapshot: $!";
            local $/;
            <$fh>;
        };
        my $entry = eval { CLIO::Util::JSON::decode_json($raw // '') };
        is(ref($entry), 'HASH', 'checkpoint is a normal memory entry');
        is($entry->{key}, 'session_progress', 'checkpoint uses the session_progress key');
        like($entry->{content} // '', qr/Iteration: 7/, 'snapshot records this session iteration');

        ok(!-e File::Spec->catfile($project_memory, 'session_progress.json'),
            'no project-level checkpoint is written');
        ok(!-e File::Spec->catfile($dir_b, 'session_progress.json'),
            'session B directory is untouched');

        # The checkpoint is a normal memory entry, so the memory tool can
        # read it. A markdown file beside the store was invisible to both
        # retrieve and list.
        my $got = $tool->retrieve({ key => 'session_progress' }, { session => $sess_a });
        ok($got->{success}, 'memory_retrieve reaches the checkpoint');
        like($got->{output} // '', qr/Iteration: 7/,
            'the retrieved checkpoint carries the snapshot');

        my $listed = $tool->list_memories({}, { session => $sess_a });
        ok($listed->{success}, 'memory_list succeeds');
        ok(grep { $_ eq 'session_progress' } @{ $listed->{output} || [] },
            'the checkpoint is listed with the other keys');
    }
}

# A plain hashref is a valid session carrier in embedded callers. Resolving
# the store must not die on it, and the session_goals route must fall back
# to the per-session file instead of calling ->can on an unblessed ref.
{
    my $result = eval {
        $tool->store(
            { key => 'session_goals', content => '[{"id":1,"title":"goal"}]' },
            { session => { session_id => $id_a } },
        );
    };
    is($@, '', 'a plain hashref session does not die');
    ok($result && $result->{success}, 'goals store through the per-session file');
}

done_testing();
