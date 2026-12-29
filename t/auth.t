#!/usr/bin/perl
#
# Tests of BackupPC_gdriveAuth, with a scratch config folder and a simulated
# Google.  Nothing is sent to Google, and /etc/backuppc is not used.
#
# Run from the project folder:  prove -l t/auth.t
#
# BPC_LIB_DIR is the folder with BackupPC's modules, to test with an installed
# version instead of this one.
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use IO::Handle;
use IO::Socket::INET;
use lib "t/lib";
use lib $ENV{BPC_LIB_DIR} || "lib";
use FakeHttp;

plan(skip_all => "BackupPC::XS is not installed") if ( !eval { require BackupPC::XS; 1 } );
require BackupPC::Lib;
diag("Using $INC{'BackupPC/Lib.pm'}");
require "./bin/BackupPC_gdriveAuth";

my $API = "BackupPC::Xfer::GDrive::API";
my $dir = tempdir(CLEANUP => 1);
mkdir("$dir/pc") || die($!);
put("config.pl", <<'CONF');
$Conf{IncrPeriod}                  = 1;
$Conf{BackupPCNightlyPeriod}       = 1;
$Conf{PoolSizeNightlyUpdatePeriod} = 16;
$Conf{Language}                    = 'en';
CONF
put("hosts", "host dhcp user moreUsers\n" . join("", map {"$_ 0 me\n"} qw(gd new shared bad end half)));

sub put
{
    my($file, $text, $mode) = @_;
    open(my $fh, ">", "$dir/$file") || die("$file: $!");
    print($fh $text);
    close($fh);
    chmod($mode // 0640, "$dir/$file") || die($!);
}

sub get
{
    my($file) = @_;
    open(my $fh, "<", "$dir/$file") || return;
    local $/;
    return scalar(<$fh>);
}

sub mode { return sprintf("%04o", (stat("$dir/$_[0]"))[2] & 07777) }

#
# The simulated Google.  @answers are used in turn, whichever API object asks.
#
my $http;
{
    no warnings qw(redefine once);
    *BackupPC::GDriveAuth::newApi = sub {
        my($conf, $kind, $host) = @_;
        my %setting = (backup => "GDriveTokenSecret", restore => "GDriveRestoreTokenSecret");
        return $API->new(
            clientId     => $conf->{GDriveClientId},
            clientSecret => $conf->{GDriveClientSecret},
            refreshToken => $kind && $conf->{$setting{$kind}},
            host         => $host,
            http         => $http,
            sleep        => sub { },
            maxRetries   => 1,
        );
    };
}

sub login
{
    my($scope, $refresh) = @_;
    my $full = $scope eq "read" ? $API->SCOPE_READ : $API->SCOPE_WRITE;
    return [
        200, {access_token => "ACCESS", scope => $full, expires_in => 3600, $refresh ? (refresh_token => $refresh) : ()}
    ];
}
sub user { return [200, {user => {emailAddress => $_[0] // "me\@example.com"}}] }
sub folder { return [200, {id => $_[0], name => $_[1], mimeType => $API->FOLDER_TYPE, trashed => $_[2] ? \1 : \0}] }

#
# Run the program with the given answers from Google and lines from the user.
# Returns the exit code and everything it printed.
#
sub run
{
    my($answers, $input, @args) = @_;
    $http = FakeHttp->new(@$answers);
    put("input", $input);
    open(my $oldIn,  "<&", \*STDIN)       || die($!);
    open(my $oldOut, ">&", \*STDOUT)      || die($!);
    open(my $oldErr, ">&", \*STDERR)      || die($!);
    open(STDIN,      "<",  "$dir/input")  || die($!);
    open(STDOUT,     ">",  "$dir/output") || die($!);
    open(STDERR,     ">&", \*STDOUT)      || die($!);
    my $exit = BackupPC::GDriveAuth::main("--conf-dir", $dir, @args);
    STDOUT->flush;
    open(STDIN,  "<&", $oldIn)  || die($!);
    open(STDOUT, ">&", $oldOut) || die($!);
    open(STDERR, ">&", $oldErr) || die($!);
    return ($exit, get("output"));
}

my $BASE = <<'CONF';
# my notes
$Conf{XferMethod} = 'rsync';   # was tar
$Conf{FullPeriod} = $Conf{IncrPeriod} * 7;
$Conf{ClientShareName2Path} = {'Old' => '/old'};
1;
CONF

subtest "a complete sign-in" => sub {
    put("pc/gd.pl", $BASE, 0644);
    pipe(my $fromProgram, my $programOut) || die($!);
    pipe(my $programIn,   my $toProgram)  || die($!);
    my $pid = fork() // die($!);
    if ( !$pid ) {
        close($fromProgram);
        close($toProgram);
        open(STDIN,  "<&", $programIn)  || die($!);
        open(STDOUT, ">&", $programOut) || die($!);
        open(STDERR, ">&", $programOut) || die($!);
        $http = FakeHttp->new(login("read", "READ-LOGIN"), user(), login("write", "WRITE-LOGIN"), user());
        my $exit = BackupPC::GDriveAuth::main("--conf-dir", $dir, "setup", "--write", "gd");
        STDOUT->flush;
        require POSIX;
        POSIX::_exit($exit);
    }
    close($programOut);
    close($programIn);
    $toProgram->autoflush(1);
    local $SIG{ALRM} = sub { kill("KILL", $pid); die("The program hangs\n") };
    alarm(30);

    my $output = "";
    my $upTo   = sub {
        my($what) = @_;
        my $part = "";
        while ( $part !~ $what ) {
            sysread($fromProgram, $part, 1, length($part)) || last;
        }
        $output .= $part;
        return $part;
    };
    print($toProgram "123.apps.googleusercontent.com\nCLIENT-SECRET\n");

    #
    # First login: the browser is on this computer
    #
    my($port, $state) = $upTo->(qr/paste it here:\n/) =~ /127\.0\.0\.1%3A(\d+).*?state=([\w-]+)/s;
    ok($port, "sign-in address shown") || diag($output) || return;
    my $browse = sub {
        my($path) = @_;
        my $browser = IO::Socket::INET->new("127.0.0.1:$port") || die($!);
        print($browser "GET $path HTTP/1.1\r\nHost: x\r\n\r\n");
        local $/;
        return scalar(<$browser>);
    };
    like($browse->("/favicon.ico"),              qr/^HTTP\/1.1 404/,             "another request is ignored");
    like($browse->("/?state=WRONG&code=EVIL"),   qr/^HTTP\/1.1 404/,             "a forged request is ignored");
    like($browse->("/?state=$state&code=4%2F0"), qr/^HTTP\/1.1 200.*Signed in/s, "the real one is accepted");

    #
    # Second login: the user pastes the address, after a mistake
    #
    ($port, $state) = $upTo->(qr/paste it here:\n/) =~ /127\.0\.0\.1%3A(\d+).*?state=([\w-]+)/s;
    print($toProgram "http://example.com/\n");
    like($upTo->(qr/Paste the full address:\n/), qr/not the address of the final page/, "a wrong address is explained");
    print($toProgram "http://127.0.0.1:$port/?state=$state&code=4%2F0X&scope=x\n");
    $upTo->(qr/\[y\/N\] /);
    print($toProgram "y\n");
    $upTo->(qr/(?!)/);
    waitpid($pid, 0);
    alarm(0);

    is($? >> 8, 0, "success") || diag($output);
    unlike($output, qr/CLIENT-SECRET|READ-LOGIN|WRITE-LOGIN/, "no secret shown");
    my $text = get("pc/gd.pl");
    is(substr($text, 0, length($BASE)), $BASE, "existing lines unchanged");
    like($text, qr/GDriveTokenSecret\} = 'READ-LOGIN'/,         "backup login saved");
    like($text, qr/GDriveRestoreTokenSecret\} = 'WRITE-LOGIN'/, "restore login saved");
    like($text, qr/XferMethod\} = 'gdrive'/,                    "transfer method saved");
    is(mode("pc/gd.pl"),     "0640", "other users can no longer read the file");
    is(get("pc/gd.pl.bak"),  $BASE,  "old version kept");
    is(mode("pc/gd.pl.bak"), "0640", "and protected too");
};

subtest "add-share" => sub {
    my $id      = "1AbCdEfGhIjKl";
    my @answers = (login("read"), folder($id, "My Laptop"), [200, {files => [{name => "Docs", mimeType => "x"}]}]);
    my $before  = get("pc/gd.pl");
    my($exit, $out) = run([@answers], "n\n", "add-share", "gd", "Laptop", "https://drive.google.com/drive/folders/$id");
    is($exit,           0,       "answer no");
    is(get("pc/gd.pl"), $before, "changes nothing");
    like($out, qr/'My Laptop' contains:\n    Docs/, "folder shown");

    ($exit, $out) =
      run([@answers], "", "add-share", "gd", "Laptop", "https://drive.google.com/drive/u/1/folders/$id?usp=sharing",
        "--yes");
    is($exit, 0, "added") || diag($out);
    my $text = get("pc/gd.pl");
    is(substr($text, 0, length($BASE)), $BASE, "existing lines unchanged");
    is(() = $text =~ /# BEGIN/g, 1, "still one block");
    my $conf = BackupPC::GDriveAuth::evalConfig($text, {IncrPeriod => 1}, "x");
    is_deeply($conf->{GDriveShareName}, ["/", "Laptop"], "shares");
    is_deeply($conf->{ClientShareName2Path}, {Old => "/old", Laptop => "id:$id"}, "paths, with the old one");
    is($conf->{GDriveTokenSecret}, "READ-LOGIN", "logins kept");
    is($conf->{FullPeriod},        7,            "other settings kept");

    ($exit) = run([@answers], "", "add-share", "gd", "Laptop", $id, "--yes");
    is($exit,           0,     "adding it again");
    is(get("pc/gd.pl"), $text, "makes no difference");
    ($exit, $out) = run([login("read"), folder("other", "x"), [200, {files => []}]],
        "", "add-share", "gd", "Laptop", "1ZZZZZZZZZZZZ", "--yes");
    is($exit, 1, "name in use refused");
    like($out, qr/already has a share/, "message");
    ($exit, $out) = run([login("read"), folder($id, "x", 1)], "", "add-share", "gd", "Y", $id);
    like($out, qr/trash/, "folder in the trash refused");
    ($exit, $out) = run([], "", "add-share", "gd", "a/b", $id);
    like($out, qr/must not/, "bad share name refused");
};

subtest "folder addresses" => sub {
    my $f = \&BackupPC::GDriveAuth::folderId;
    is($f->($_), "1AbCdEfGhIj-_", $_) foreach (
        "1AbCdEfGhIj-_",
        "id:1AbCdEfGhIj-_",
        "https://drive.google.com/drive/folders/1AbCdEfGhIj-_",
        "https://drive.google.com/drive/u/0/folders/1AbCdEfGhIj-_?resourcekey=0-x",
        "https://drive.google.com/open?id=1AbCdEfGhIj-_&usp=x",
    );
    ok(!eval { $f->($_); 1 }, "refused: $_")
      foreach ( "", "Work", "https://drive.google.com/drive/my-drive", "https://evil.com/folders/1AbCdEfGhIj-_" );
};

subtest "check" => sub {
    my @good =
      (login("read"), user(), login("write"), user(), folder("ROOT", "My Drive"), folder("1AbCdEfGhIjKl", "My Laptop"));
    my $before = get("pc/gd.pl");
    my($exit, $out) = run([@good], "", "check", "gd");
    is($exit, 0, "all well") || diag($out);
    like($out, qr/share 'Laptop' is folder 'My Laptop'/, "share tested");
    unlike($out, qr/CLIENT-SECRET|LOGIN'/, "no secret shown");
    is(get("pc/gd.pl"), $before, "file unchanged");

    chmod(0644, "$dir/pc/gd.pl");
    ($exit, $out) = run([[400, {error => "invalid_grant"}], login("write"), user()], "", "check", "gd");
    is($exit, 1, "problems found");
    like($out, qr/every user of this server can read/, "readable file reported");
    like($out, qr/expired or was revoked/,             "expired login reported");
    like($out, qr/2 problems found/,                   "counted");
    chmod(0640, "$dir/pc/gd.pl");

    ($exit, $out) = run([login("read"), user("a\@x"), login("write"), user("b\@x"), @good[4, 5]], "", "check", "gd");
    like($out, qr/different Google accounts: a\@x, b\@x/, "two accounts reported");
};

subtest "files that are not changed" => sub {
    my @add = (login("read"), folder("1AbCdEfGhIjKl", "F"), [200, {files => []}]);
    my $try = sub {
        my($host, $message) = @_;
        my $before = get("pc/$host.pl");
        my($exit, $out) = run([@add], "", "add-share", $host, "F", "1AbCdEfGhIjKl", "--yes");
        is($exit, 1, "$host refused");
        like($out, $message, "message");
        is(get("pc/$host.pl"), $before, "unchanged");
    };
    my $login = join("", map {"\$Conf{$_} = 'x';\n"} qw(GDriveClientId GDriveClientSecret GDriveTokenSecret));
    symlink("gd.pl", "$dir/pc/shared.pl") || die($!);
    put("pc/bad.pl",  "\$Conf{X = 1;\n");
    put("pc/end.pl",  "${login}1;\n__END__\nnotes\n");
    put("pc/half.pl", "$login# BEGIN settings written by BackupPC_gdriveAuth\n");
    $try->("shared",  qr/symbolic link to gd\.pl/);
    $try->("bad",     qr/has an error/);
    $try->("end",     qr/would get a wrong value/);
    $try->("half",    qr/only one of the two lines/);
    $try->("unknown", qr/no host 'unknown'/);
    $try->("../gd",   qr/not a valid host name/);
};

subtest "client file" => sub {
    put("client.json", '{"installed":{"client_id":"I","client_secret":"S"}}');
    is_deeply([BackupPC::GDriveAuth::askClient({"client-file" => "$dir/client.json"})], ["I", "S"], "read");
    put("client.json", '{"web":{"client_id":"I","client_secret":"S"}}');
    ok(!eval { BackupPC::GDriveAuth::askClient({"client-file" => "$dir/client.json"}); 1 }, "wrong kind refused");
    like($@, qr/Desktop app/, "message");
};

subtest "a new config file" => sub {
    my $config = BackupPC::GDriveAuth::readConfig({"conf-dir" => $dir}, "NEW");
    open(my $null, ">", "/dev/null");
    my $old = select($null);
    ok(BackupPC::GDriveAuth::writeConfig({yes => 1}, $config, {GDriveClientId => "it's"}), "written");
    select($old);
    is(mode("pc/new.pl"), "0640", "protected");
    like(get("pc/new.pl"), qr/'it\\'s'/, "value quoted");
    ok(!-e "$dir/pc/new.pl.bak", "no empty backup copy");
};

subtest "command line" => sub {
    foreach my $line ( "", "nope", "check", "check a b", "setup --backup-only --restore-only", "--nope" ) {
        is((run([], "", split(" ", $line)))[0], 2, "refused: '$line'");
    }
    my($exit, $out) = run([], "", "--help");
    is($exit, 0, "help");
    like($out, qr/EXIT STATUS/, "complete");
};
done_testing();
