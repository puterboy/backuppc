#!/usr/bin/perl
#
# Tests of BackupPC::Xfer::GDrive::API with a simulated Google, and of its
# certificate check with a local server.  Nothing is sent to Google.
#
# Run from the project folder:  prove -l t/api.t
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use IO::Socket::INET;
use JSON::PP;
use lib "t/lib";
use FakeHttp;
use BackupPC::Xfer::GDrive::API;

my $CLASS = "BackupPC::Xfer::GDrive::API";
my(@waits, @log);

#
# An API object that gets the given answers, one for each request
#
sub api
{
    my(@answers) = @_;
    my $http = FakeHttp->new(@answers);
    @waits = @log = ();
    my $api = $CLASS->new(
        clientId     => "ID",
        clientSecret => "SECRET",
        refreshToken => "REFRESH",
        host         => "gd",
        maxRetries   => 3,
        http         => $http,
        sleep        => sub { push(@waits, $_[0]) },
        log          => sub { push(@log, $_[0]) },
    );
    return ($api, $http);
}

sub token { return [200, {access_token => "ACCESS", expires_in => 3600, scope => $_[0] // $CLASS->SCOPE_READ}] }

sub apiError
{
    my($status, $reason) = @_;
    return [$status, {error => {code => $status, message => "Text for $reason", errors => [{reason => $reason}]}}];
}

subtest "a normal request" => sub {
    my($api, $http) = api(token(), [200, {user => {emailAddress => "a\@b"}}], [200, {id => "x"}]);
    is($api->account->{emailAddress}, "a\@b", "answer");
    is($api->item("x y/z")->{id},     "x",    "second answer");
    my @sent = $http->sent;
    is(scalar(@sent), 3, "one login for both requests");
    like($sent[0]{url},              qr{^https://oauth2\.googleapis\.com/token$},        "login address");
    like($sent[0]{options}{content}, qr/refresh_token=REFRESH/,                          "login sent");
    like($sent[1]{url},              qr{^https://www\.googleapis\.com/drive/v3/about\?}, "request address");
    is($sent[1]{options}{headers}{Authorization}, "Bearer ACCESS", "access token sent");
    like($sent[2]{url}, qr{/files/x%20y%2Fz\?}, "ID escaped");
};

subtest "access levels" => sub {
    foreach my $case ( ["READ", "READ", 1], ["READ", "WRITE", 0], ["WRITE", "READ", 1], ["WRITE", "WRITE", 1] ) {
        my($has, $needs, $expect) = @$case;
        my %scope = (READ => $CLASS->SCOPE_READ, WRITE => $CLASS->SCOPE_WRITE);
        my($api) = api(token("openid $scope{$has}"));
        is($api->hasScope($scope{$needs}), $expect, "login for $has, needs $needs");
    }
};

subtest "temporary errors are retried" => sub {
    foreach my $answer (
        apiError(403, "userRateLimitExceeded"),
        apiError(429, "rateLimitExceeded"),
        apiError(500, "backendError"),
        [503, "<html>busy</html>"],
        [599, "Timed out while waiting for socket"],
        [200, '{"user": {'],
      ) {
        my($api) = api(token(), $answer, $answer, [200, {user => {}}]);
        ok($api->account, "status $answer->[0] retried");
        is(scalar(@waits), 2, "two waits");
        ok($waits[0] >= 1 && $waits[0] < 2 && $waits[1] >= 2 && $waits[1] < 3, "growing waits");
    }
    my($api) = api(token(), [429, "", {"retry-after" => 30}], [200, {user => {}}]);
    $api->account;
    is($waits[0], 30, "Google's own wait is obeyed");

    ($api) = api(token(), (apiError(500, "backendError")) x 4);
    ok(!$api->account, "gives up");
    is(scalar(@waits),        3,      "after the set number of retries");
    is($api->error->{action}, "stop", "and stops the run");
};

subtest "lasting errors are not retried" => sub {
    my @cases = (
        [apiError(404, "notFound"),                "item", qr/Text for notFound/],
        [apiError(403, "cannotDownloadFile"),      "item", qr/Text for/],
        [apiError(403, "accessNotConfigured"),     "stop", qr/step 2/],
        [apiError(403, "insufficientPermissions"), "stop", qr/setup --write gd/],
        [apiError(403, "storageQuotaExceeded"),    "stop", qr/no storage space/],
        [[599, "Could not connect to 'x:443': Name or service not known"], "stop", qr/DNS/],
        [[599, "SSL connection failed for x: certificate verify failed"],  "stop", qr/Nothing was sent/],
        [[302, "", {location => "https://elsewhere/"}], "item", qr/302/],
    );
    foreach my $case ( @cases ) {
        my($answer, $action, $message) = @$case;
        my($api) = api(token(), $answer);
        ok(!$api->account, "$answer->[0] fails");
        is($api->error->{action}, $action, "action $action");
        like($api->error->{message}, $message, "message helps");
        is(scalar(@waits), 0, "no wait");
    }
};

subtest "login problems" => sub {
    my($api) = api([400, {error => "invalid_grant", error_description => "Token has been expired or revoked."}]);
    ok(!$api->account, "expired login");
    like($api->error->{message}, qr/expired or was revoked.*BackupPC_gdriveAuth setup --write gd.*7 days/s, "message");
    ($api) = api([401, {error => "invalid_client", error_description => "Unauthorized"}]);
    ok(!$api->account, "wrong client");
    like($api->error->{message}, qr/GDriveClientSecret/, "message");
    ($api) = api();
    $api->{refreshToken} = "";
    ok(!$api->account, "login not set");
    like($api->error->{message}, qr/the saved login is not set for host 'gd'/, "message");

    ($api, my $http) = api(token(), apiError(401, "authError"), token(), [200, {user => {}}]);
    ok($api->account, "a login that Google ended early is renewed");
    is(scalar($http->sent), 4, "with one more login");
    ($api, $http) = api(token(), apiError(401, "authError"), token(), apiError(401, "authError"));
    ok(!$api->account, "but only once");
};

subtest "signing in" => sub {
    my($api, $http) = api([200, {access_token => "A", refresh_token => "NEW", scope => $CLASS->SCOPE_READ}]);
    my $verifier = $CLASS->can("randomSecret")->();
    like($verifier, qr/^[\w-]{43}$/, "random secret");
    isnt($verifier, $CLASS->can("randomSecret")->(), "a new one each time");

    #
    # This pair is the example in RFC 7636, appendix B
    #
    my $url = $api->signInUrl(
        redirectUri => "http://127.0.0.1:5000",
        scope       => $CLASS->SCOPE_READ,
        state       => "STATE",
        verifier    => "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    );
    like($url, qr/code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM(&|$)/, "PKCE challenge");
    like($url, qr/redirect_uri=http%3A%2F%2F127\.0\.0\.1%3A5000/, "return address");
    unlike($url, qr/SECRET/, "no secret in the address");
    is($api->exchangeCode(code => "CODE", verifier => $verifier, redirectUri => "x"), "NEW", "login returned");
    like(($http->sent)[0]{options}{content}, qr/code_verifier=\Q$verifier\E/, "verifier sent");

    ($api) = api([200, {access_token => "A"}]);
    ok(!$api->exchangeCode(code => "CODE", verifier => "V", redirectUri => "x"), "no login to save");
};

subtest "folders by path" => sub {
    my($api, $http) = api(
        token(),
        [200, {id => "ROOT"}],
        [200, {files => [{id => "1", name => "WORK"}, {id => "2", name => "Work"}, {id => "3", name => "Work"}]}],
        [200, {files => [{id => "4", name => "It's"}]}],
    );
    is($api->folderByPath("/Work/It's")->{id}, "4", "found");
    my @sent = $http->sent;
    like($sent[3]{url}, qr/%27It%5C%27s%27/,   "quote in a name escaped");
    like($sent[3]{url}, qr/%272%27(\+|%20)in/, "case respected, oldest folder used");
    ($api) = api(token(), [200, {id => "ROOT"}], [200, {files => []}]);
    ok(!$api->folderByPath("/Nope"), "not found");
    like($api->error->{message}, qr{no folder '/Nope'}, "message");
};

subtest "listings" => sub {
    my $page = sub { my($next, @ids) = @_; return [200, {files => [map { {id => $_} } @ids], nextPageToken => $next}] };
    my $ids = sub { return join(" ", map { $_->{id} } @{$_[0] || []}) };

    my($api, $http) = api(token(), $page->("T1", 1, 2), $page->("T2"), $page->(undef, 3));
    my $items = $api->list("x", "S", "id", resourceKeys => {b => "k2", a => "k1"});
    is($ids->($items), "1 2 3", "all pages, also after an empty one");
    my @sent = $http->sent;
    like($sent[2]{url}, qr/pageToken=T1/, "position sent");
    is($sent[3]{options}{headers}{"X-Goog-Drive-Resource-Keys"}, "a/k1,b/k2", "resource keys sent with each page");
    unlike($sent[1]{url}, qr/resourceKeys/, "and not in the address");

    ($api) = api(token(), $page->("T1", 1, 2), $page->(undef, 3));
    is($ids->($api->list("x", "S", "id", keep => sub { $_[0]{id} != 2 })), "1 3", "selected items");

    ($api) = api(token(), $page->("T1", 1), apiError(400, "invalid"), $page->("T1", 1), $page->(undef, 2));
    is($ids->($api->list("x", "S", "id")), "1 2", "stale position: started again, nothing twice");
    is(scalar(@log), 1, "and logged");
    ($api) = api(token(), ($page->("T1", 1), apiError(400, "invalid")) x 3);
    ok(!$api->list("x", "S", "id"), "but not for ever");
    ($api) = api(token(), apiError(400, "invalid"));
    ok(!$api->list("x", "S", "id"), "a bad request is not repeated");

    ($api) = api(token(), $page->("T1", 1), apiError(404, "notFound"));
    ok(!$api->list("x", "S", "id"), "an error on a later page: no partial result");
    ($api) = api(token(), [200, {files => [{id => 1}], incompleteSearch => JSON::PP::true}]);
    ok(!$api->list("x", "S", "id"), "an incomplete search fails");
    is($api->error->{action}, "stop", "and stops the run");

    ($api, $http) = api(token(), [200, {startPageToken => "P"}], [200, {changes => [{fileId => "x"}]}]);
    is($api->changesSince($api->changePosition, "id")->[0]{fileId}, "x", "changes");
    like(($http->sent)[2]{url}, qr/pageToken=P/, "since the position");
};

subtest "compressed answers" => sub {
    require Compress::Zlib;
    my $packed = Compress::Zlib::memGzip('{"user": {"emailAddress": "a@b"}}');
    my %gzip   = ("content-encoding" => "gzip");
    my($api, $http) = api(token(), [200, $packed, \%gzip]);
    is($api->account->{emailAddress}, "a\@b", "unpacked");
    is(($http->sent)[1]{options}{headers}{"Accept-Encoding"}, "gzip", "asked for");
    ($api) = api(token(), [200, substr($packed, 0, 20), \%gzip], [200, {user => {}}]);
    ok($api->account, "a damaged one is requested again");
    my $error = Compress::Zlib::memGzip('{"error": {"message": "M", "errors": [{"reason": "notFound"}]}}');
    ($api) = api(token(), [404, $error, \%gzip]);
    $api->account;
    is($api->error->{reason}, "notFound", "errors are unpacked too");
};

subtest "no secrets in messages" => sub {
    foreach my $answer ( [599, "Timed out"], apiError(500, "backendError"), [400, {error => "invalid_grant"}] ) {
        my($api) = api(token(), ($answer) x 4);
        $api->account;
        unlike(join("\n", @log, $api->error->{message}), qr/SECRET|REFRESH|ACCESS/, "status $answer->[0]");
    }
};

subtest "the server's certificate is checked" => sub {
    my $dir = tempdir(CLEANUP => 1);
    plan(skip_all => "openssl is not installed")
      if (
        system(
                "openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost -keyout $dir/key"
              . " -out $dir/cert >/dev/null 2>&1"
        ) != 0
      );
    my $free = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1") || die($!);
    my $port = $free->sockport;
    close($free);
    my $pid = fork() // die($!);
    if ( !$pid ) {
        open(STDIN,  "<", "/dev/null");
        open(STDOUT, ">", "/dev/null");
        open(STDERR, ">", "/dev/null");
        exec("openssl", "s_server", "-accept", $port, "-key", "$dir/key", "-cert", "$dir/cert", "-www");
        exit(1);
    }
    for ( 1 .. 50 ) {
        last if ( IO::Socket::INET->new("127.0.0.1:$port") );
        select(undef, undef, undef, 0.1);
    }

    my $try = sub { return $CLASS->can("_newHttp")->(5)->get("https://localhost:$port/") };
    my $response = $try->();
    is($response->{status}, 599, "unknown certificate refused");
    my($api) = api();
    is(($api->_judge($response))[1], "certificate", "and recognized: $response->{content}");
    {
        local $ENV{SSL_CERT_FILE} = "$dir/cert";
        is($try->()->{status}, 200, "accepted once it is trusted");
    }
    kill("TERM", $pid);
    waitpid($pid, 0);
};
done_testing();
