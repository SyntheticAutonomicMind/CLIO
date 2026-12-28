#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt
#
# Regression tests: request payload temp files must be removed when the
# request finishes, and a local disk failure must be reported as a
# non-retryable local I/O error - never as "Connection error. Retrying...
# (attempt 7/∞)".
#
# Bug: CLIO::Compat::HTTP staged each streaming request's payload in a
# File::Temp file created with UNLINK => 1, which only unlinks at program
# exit - and the streaming path never unlinked it at all. A long-running
# session therefore leaked one payload per API request (multi-MB for a
# long context) into /tmp. Once the tmpfs filled:
#
#   write(4, "{\"max_tokens\":131072,\"messages\":", 8192) = -1 ENOSPC
#
# was ignored (print return value unchecked), curl was handed a 0-byte
# payload and could not write its own -D header dump either (curl exit 23),
# the 599 was classified connection_error with an unbounded budget, and the
# session looped on "Connection error. Retrying..." forever.
#
# Ctrl-C appeared to fix it only because the SIGINT cleanup handler calls
# exit 0, whose END blocks unlink every temp file the process accumulated.
# ESC interrupt leaves the process (and its temp files) alive, so the next
# attempt hit ENOSPC again.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";

use Test::More;
use IO::Socket::INET;
use POSIX ();

use CLIO::Core::Config;
use CLIO::Core::APIManager;
use CLIO::Core::API::ErrorHandler;
use CLIO::Core::API::ResponseHandler;
use CLIO::Compat::HTTP;

# A private TMPDIR for this process so leftovers can be counted reliably.
# File::Spec caches but re-checks TMPDIR between calls, so setting it before
# the first File::Temp call is enough.
my $test_tmp = "/tmp/clio-test-local-disk-$$";
mkdir $test_tmp or die "cannot create $test_tmp: $!";
$ENV{TMPDIR} = $test_tmp;

END {
    unlink glob("$test_tmp/*");
    rmdir $test_tmp;
}

sub stash_files {
    return sort glob("$test_tmp/*");
}

# ══════════════════════════════════════════════════════════════════════════
# 1. curl's local-disk exit codes are named and classified as local I/O
# ══════════════════════════════════════════════════════════════════════════

subtest 'curl exit 23 and 26 are local disk failures, not connection errors' => sub {
    my $http = CLIO::Compat::HTTP->new(timeout => 30);

    my ($subtype, $desc) = $http->_classify_curl_failure(23, 0, 0.2, '');
    is($subtype, 'write_error', 'exit 23 names a local write error');
    like($desc, qr/write/i, 'description says the disk write failed');

    ($subtype, $desc) = $http->_classify_curl_failure(26, 0, 0.2, '');
    is($subtype, 'read_error', 'exit 26 names a local read error');

    ok(CLIO::Core::API::ResponseHandler::is_local_write_subtype('write_error'),
        'write_error is a local-write subtype');
    ok(CLIO::Core::API::ResponseHandler::is_local_write_subtype('read_error'),
        'read_error is a local-write subtype');
    ok(CLIO::Core::API::ResponseHandler::is_local_write_subtype('local_write_failed'),
        'local_write_failed is a local-write subtype');

    ok(!CLIO::Core::API::ResponseHandler::is_local_write_subtype('connection_reset'),
        'connection_reset is NOT a local-write subtype');
    ok(!CLIO::Core::API::ResponseHandler::is_local_write_subtype('dns_failure'),
        'dns_failure is NOT a local-write subtype');
    ok(!CLIO::Core::API::ResponseHandler::is_local_write_subtype(undef),
        'undef is NOT a local-write subtype');
};

# ══════════════════════════════════════════════════════════════════════════
# 2. The payload staging helper writes the payload and can be cleaned up
# ══════════════════════════════════════════════════════════════════════════

subtest '_request_body_file stages the payload' => sub {
    my $http = CLIO::Compat::HTTP->new(timeout => 30);
    my $payload = '{"max_tokens":131072,"messages":[{"role":"user","content":"hi"}]}';

    my ($file, $failure) = $http->_request_body_file($payload);
    ok(!defined $failure, 'no failure for a writable temp dir');
    ok(defined $file && -f $file, 'payload temp file exists');
    like($file, qr/^\Q$test_tmp\E\//, 'temp file is inside the private TMPDIR');

    open my $fh, '<', $file or die "open $file: $!";
    local $/;
    my $got = <$fh>;
    close $fh;
    is($got, $payload, 'file content is byte-identical to the payload');

    unlink $file;
};

# ══════════════════════════════════════════════════════════════════════════
# 3. A payload that cannot be written is a local failure, not a curl run
# ══════════════════════════════════════════════════════════════════════════

subtest 'a payload write failure returns local_write_failed instead of running curl' => sub {
    plan skip_all => 'requires a POSIX shell with ulimit -f' if $^O eq 'MSWin32';

    # RLIMIT_FSIZE = 0 makes every write to a regular file fail with EFBIG -
    # the same shape as the ENOSPC the trace showed (write(4, ...) = -1).
    # Run the probe in a child so the limit cannot leak into this process.
    my $probe = "$test_tmp/probe_body_write.pl";
    open my $pfh, '>', $probe or die "write probe: $!";
    print $pfh <<'PROBE';
BEGIN { $SIG{XFSZ} = 'IGNORE'; }
use lib $ENV{CLIO_LIB};
use CLIO::Compat::HTTP;
my $http = CLIO::Compat::HTTP->new();
my ($file, $failure) = $http->_request_body_file('x' x 50_000);
if (!$failure) { exit 3; }
exit(($failure->{connection_subtype} // '') eq 'local_write_failed' ? 0 : 4);
PROBE
    close $pfh;

    local $ENV{CLIO_LIB} = "$RealBin/../../lib";
    my $rc = system('sh', '-c', "ulimit -f 0; exec '$^X' -I\$CLIO_LIB '$probe'");
    is($rc >> 8, 0,
        'payload write failure surfaces as local_write_failed (not a curl exit code)');

    unlink $probe;
    unlink glob("$test_tmp/*");
};

# ══════════════════════════════════════════════════════════════════════════
# 4. A streaming request leaves no temp files behind
# ══════════════════════════════════════════════════════════════════════════

subtest 'a streaming request removes its payload and scratch files' => sub {
    my $curl = `command -v curl 2>/dev/null`;
    chomp $curl;
    plan skip_all => 'curl not available' unless $curl;

    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,
        Proto     => 'tcp',
        Listen    => 5,
        ReuseAddr => 1,
    );
    plan skip_all => 'cannot bind a local listener' unless $listener;
    my $port = $listener->sockport;

    my $body = "data: {\"ok\":true}\n\n";
    my $srv_pid = fork();
    die "fork failed: $!" unless defined $srv_pid;
    if ($srv_pid == 0) {
        my $conn = $listener->accept();
        POSIX::_exit(1) unless $conn;
        # Read request head + body (Content-Length), then answer.
        my $req = '';
        while ($req !~ /\r\n\r\n/) {
            my $buf;
            my $n = sysread($conn, $buf, 4096);
            last unless $n;
            $req .= $buf;
        }
        my $len = 0;
        if ($req =~ /^Content-Length:\s*(\d+)/mi) { $len = $1 }
        my $have = 0;
        if ($req =~ /\r\n\r\n(.*)/s) { $have = length($1) }
        while ($have < $len) {
            my $buf;
            my $n = sysread($conn, $buf, 4096);
            last unless $n;
            $have += $n;
        }
        print $conn "HTTP/1.1 200 OK\r\n"
                  . "Content-Type: text/event-stream\r\n"
                  . "Content-Length: " . length($body) . "\r\n"
                  . "Connection: close\r\n\r\n"
                  . $body;
        close $conn;
        # _exit: do not run the parent's END blocks in the server child
        # (they would delete the shared test TMPDIR mid-run).
        POSIX::_exit(0);
    }
    close $listener;

    my $marker  = 'CLIO_PAYLOAD_MARKER_' . $$;
    my $payload = '{"model":"test","messages":[{"role":"user","content":"' . $marker . '"}]}';

    my $http = CLIO::Compat::HTTP->new(timeout => 10, connect_timeout => 5);
    my $req  = CLIO::Compat::HTTP::Request->new('POST', "http://127.0.0.1:$port/v1/chat/completions");
    $req->header('content-type', 'application/json');
    $req->content($payload);

    my $resp = $http->request($req, sub { });
    waitpid($srv_pid, 0);

    is($resp->{status}, 200, 'streaming request succeeded');
    is($resp->{content}, $body, 'streamed body arrived');

    my @after = stash_files();
    is(scalar(@after), 0, 'no payload/header/stderr temp files remain in TMPDIR')
        or diag("left behind: @after");

    # Belt and braces: nothing left anywhere in the private tmpdir carries
    # the request payload.
    my $leaked = grep {
        open my $fh, '<', $_ or next;
        my $head = '';
        read($fh, $head, 4096);
        close $fh;
        index($head, $marker) >= 0;
    } glob("$test_tmp/*");
    is($leaked, 0, 'no file containing the request payload remains');
};

# ══════════════════════════════════════════════════════════════════════════
# 5. ResponseHandler: a local 599 is a non-retryable local_io_error
# ══════════════════════════════════════════════════════════════════════════

{
    package Test599Response;
    sub new {
        my ($class, %kw) = @_;
        return bless {
            status             => $kw{status} // 599,
            code               => $kw{status} // 599,
            reason             => $kw{reason} // 'curl exit code 23',
            connection_subtype => $kw{connection_subtype},
            curl_exit          => $kw{curl_exit},
            headers            => {},
            content            => '',
        }, $class;
    }
    sub code            { $_[0]{code} }
    sub message         { $_[0]{reason} }
    sub status_line     { $_[0]{status} . ' ' . $_[0]{reason} }
    sub decoded_content { '' }
    sub is_success      { 0 }
    sub header          { undef }
    sub headers         { {} }
}

subtest 'ResponseHandler classifies a local write 599 as local_io_error' => sub {
    my $handler = CLIO::Core::API::ResponseHandler->new();

    my $resp = Test599Response->new(
        connection_subtype => 'local_write_failed',
        reason => 'could not write the 4712033-byte request payload to /tmp/: No space left on device',
        curl_exit => undef,
    );
    my $result = $handler->handle_error_response($resp, '', 1);

    is($result->{error_type}, 'local_io_error', 'classified as local_io_error');
    ok(!$result->{retryable}, 'not retryable - a full disk does not empty by retrying');
    ok(!defined $result->{retry_after} || !$result->{retry_after}, 'no retry_after scheduled');
    like($result->{error}, qr/Local disk error/, 'message names a local disk error');
    like($result->{error}, qr/No space left on device/, 'provider/tempdir detail carried through');
    like($result->{error}, qr/Free space/, 'tells the user what to do');

    # curl exit 23 (could not write its -D header dump) has the same shape.
    my $resp23 = Test599Response->new(
        connection_subtype => 'write_error',
        reason => 'could not write to disk (is the temporary directory full?)',
        curl_exit => 23,
    );
    my $result23 = $handler->handle_error_response($resp23, '', 1);
    is($result23->{error_type}, 'local_io_error', 'curl exit 23 subtype is local_io_error');
    ok(!$result23->{retryable}, 'curl exit 23 subtype is not retryable');

    # A genuine connection 599 keeps its current classification and budget.
    my $conn = Test599Response->new(connection_subtype => 'connection_reset');
    my $conn_result = $handler->handle_error_response($conn, '', 1);
    is($conn_result->{error_type}, 'connection_error', 'connection_reset stays connection_error');
    ok($conn_result->{retryable}, 'connection_reset stays retryable');
    is($conn_result->{retry_after}, 3, 'connection_reset keeps its retry_after');
};

# ══════════════════════════════════════════════════════════════════════════
# 6. ErrorHandler: local_io_error returns immediately, no retry loop
# ══════════════════════════════════════════════════════════════════════════

subtest 'ErrorHandler stops immediately on local_io_error' => sub {
    my $dir = "$test_tmp/config-$$";
    mkdir $dir;

    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->set("provider", "llama.cpp", 0);
    $config->set("api_base", "http://127.0.0.1:8080/v1/chat/completions", 0);
    $config->set("model", "local-model", 0);

    my $api = CLIO::Core::APIManager->new(debug => 0, config => $config);
    my $wo  = bless { api_manager => $api }, "CLIO::Core::WorkflowOrchestrator";

    my $response = {
        success     => 0,
        error       => "Local disk error: could not write the 4712033-byte request payload to "
                     . "/tmp/: No space left on device. The request was not sent. "
                     . "Free space in the temporary directory (\/tmp) and try again.",
        retryable   => 0,
        error_type  => 'local_io_error',
    };

    my @sys_msgs;
    my @messages = ({ role => 'user', content => 'continue' });
    my $ctx = {
        messages            => \@messages,
        retry_count         => \(my $rc = 3),
        session_error_count => \(my $sec = 0),
        iteration           => 1,
        tool_calls_made     => [],
        session             => {},
        on_system_message   => sub { push @sys_msgs, $_[0] },
        max_retries         => 3,
        max_server_retries  => 0,
        max_session_errors  => 10,
        max_rate_limit_retries => 0,
    };

    my $result = CLIO::Core::API::ErrorHandler::handle_api_error($wo, $response, $ctx);
    ok(ref $result, 'handle_api_error returns a result, not "retry"');
    is($result->{success}, 0, 'result is a failure');
    like($result->{error}, qr/Local disk error/, 'the actionable message is returned');
    is(scalar(@sys_msgs), 0, 'no retry system message emitted');
    is(scalar(@messages), 1, 'no SYSTEM ERROR user message injected into the history');
    is($rc, 3, 'retry counter is untouched');

    ok(CLIO::Core::API::ErrorHandler::_routing_should_skip($response),
        'model routing skips local_io_error - another model cannot free the disk');
    ok(!CLIO::Core::API::ErrorHandler::_routing_should_skip({ error_type => 'connection_error' }),
        'connection_error is still routable');
};

# ══════════════════════════════════════════════════════════════════════════
# 7. End to end: a body-write failure never reaches the network
# ══════════════════════════════════════════════════════════════════════════

subtest 'a request whose payload cannot be staged returns a 599 local_write_failed' => sub {
    plan skip_all => 'requires a POSIX shell with ulimit -f' if $^O eq 'MSWin32';

    my $curl = `command -v curl 2>/dev/null`;
    chomp $curl;
    plan skip_all => 'curl not available' unless $curl;

    # Same RLIMIT_FSIZE trick as above, but through the full request() path:
    # the staging write fails, so no payload reaches curl and the response
    # carries the local_write_failed subtype rather than a curl exit code.
    my $probe = "$test_tmp/probe_request_write.pl";
    open my $pfh, '>', $probe or die "write probe: $!";
    print $pfh <<'PROBE';
BEGIN { $SIG{XFSZ} = 'IGNORE'; }
use lib $ENV{CLIO_LIB};
use CLIO::Compat::HTTP;
my $http = CLIO::Compat::HTTP->new(timeout => 5);
my $req = CLIO::Compat::HTTP::Request->new('POST', 'http://127.0.0.1:1/never');
$req->header('content-type', 'application/json');
$req->content('{"model":"test","messages":[]}');
my $resp = $http->request($req, sub { });
exit(0) if ($resp->{status} // 0) == 599
        && ($resp->{connection_subtype} // '') eq 'local_write_failed'
        && !$resp->{success};
exit(9);
PROBE
    close $pfh;

    local $ENV{CLIO_LIB} = "$RealBin/../../lib";
    my $rc = system('sh', '-c', "ulimit -f 0; exec '$^X' -I\$CLIO_LIB '$probe'");
    is($rc >> 8, 0,
        'request() reports 599 + local_write_failed when the payload cannot be written');

    unlink $probe;
    unlink glob("$test_tmp/*");
};

# ══════════════════════════════════════════════════════════════════════════
# 8. ShellSyntax removes the syntax-check script after the check
# ══════════════════════════════════════════════════════════════════════════

subtest 'ShellSyntax removes its temp script after the check' => sub {
    require CLIO::Util::ShellSyntax;

    my $defect = CLIO::Util::ShellSyntax::check_shell_syntax('echo hello');
    is($defect, undef, 'a valid command passes the syntax check');

    my @left = glob("$test_tmp/clio_synchk_*");
    is(scalar(@left), 0, 'no clio_synchk temp script remains in TMPDIR')
        or diag("left behind: @left");
};

done_testing();