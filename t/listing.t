#!/usr/bin/perl
#
# Tests of BackupPC::Xfer::GDrive::Listing with a simulated Google Drive.
#
# Run from the project folder:  prove -l t/listing.t
#
# LISTING_SEED repeats an earlier run of the random test.
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use lib "t/lib";
use FakeDrive;
use BackupPC::Xfer::GDrive::API;
use BackupPC::Xfer::GDrive::Filter;
use BackupPC::Xfer::GDrive::Formats;
use BackupPC::Xfer::GDrive::Listing;
use BackupPC::Xfer::GDrive::Names;

my @log;

#
# A listing of a simulated Drive, and a function that visits folders and
# collects what they hold, as the transport will: a later visit of the same
# folder replaces the result of the first one, and removes what is gone
#
sub listing
{
    my($drive, $conf, %more) = @_;
    @log = ();
    my $api = BackupPC::Xfer::GDrive::API->new(
        clientId     => "ID",
        clientSecret => "SECRET",
        refreshToken => "REFRESH",
        http         => $drive,
        maxRetries   => 1,
        sleep        => sub { },
    );
    my($filter, $err) = BackupPC::Xfer::GDrive::Filter->fromConf($conf || {}, "/");
    die($err) if ( $err );
    return BackupPC::Xfer::GDrive::Listing->new(
        api     => $api,
        names   => BackupPC::Xfer::GDrive::Names->new($conf || {}),
        formats => BackupPC::Xfer::GDrive::Formats->new($conf || {}),
        filter  => $filter,
        log     => sub { push(@log, $_[0]) },
        %more,
    );
}

sub visitor
{
    my($folders, $order) = @_;
    return sub {
        my($folder) = @_;
        push(@$order, $folder->{path}) if ( $order );
        $folders->{$folder->{path}} = $folder;
        my $prefix = $folder->{path} eq "" ? "" : "$folder->{path}/";
        my %here = map { $_->{path} => 1 } @{$folder->{entries}};
        foreach my $path ( keys(%$folders) ) {
            next if ( $path eq "" || $path !~ m{^(\Q$prefix\E[^/]+)} );
            delete($folders->{$path}) if ( !$here{$1} );
        }
        return 1;
    };
}

#
# All paths in the result, starting at the top, so that only folders that are
# still listed by their parent count
#
sub paths
{
    my($folders, $path) = @_;
    my $folder = $folders->{$path // ""} or return "(never listed: $path)";
    return map { ($_->{path}, $_->{kind} eq "dir" ? paths($folders, $_->{path}) : ()) } @{$folder->{entries}};
}

sub sample
{
    my(%options) = @_;
    return FakeDrive->new(%options)->add("W", "ROOT", "Work", "folder")->add("P", "ROOT", "Photos", "folder")
      ->add("W1", "W", "2024", "folder")->add("f1", "ROOT", "a.txt")->add("f2", "W", "b.txt")->add("f3", "W1", "c.txt")
      ->add("f4", "W1", "d.txt")->add("d1", "W1", "Notes", "document")->add("p1", "P", "x.jpg");
}

#
# True if $id is $folder or in it
#
sub isInside
{
    my($drive, $id, $folder) = @_;
    while ( defined($id) ) {
        return 1 if ( $id eq $folder );
        ($id) = @{$drive->{items}{$id}{parents} || []};
    }
    return 0;
}

my @SAMPLE = qw(
  Photos Photos/x.jpg Work Work/2024 Work/2024/Notes.gdoc.docx Work/2024/c.txt Work/2024/d.txt Work/b.txt a.txt
);

subtest "a small drive" => sub {
    my $drive = sample();
    my(%folders, @order);
    ok(listing($drive)->walk("root", visitor(\%folders, \@order)), "walked");
    is_deeply([paths(\%folders)], \@SAMPLE, "paths");
    is(scalar(@order), 4, "each folder once");
    my %seen;
    foreach my $path ( @order ) {
        ok($path !~ m{^(.*)/} || $seen{$1}, "'$path' comes after the folder it is in");
        $seen{$path} = 1;
    }

    my($file) = grep { $_->{name} eq "a.txt" } @{$folders{""}{entries}};
    is($file->{kind},  "file",                             "kind");
    is($file->{size},  5,                                  "size");
    is($file->{md5},   "5d41402abc4b2a76b9719d911017c592", "MD5");
    is($file->{mtime}, 1_500_000_300,                      "date, in whole seconds");
    is($file->{drive}{id}, "f1", "Google's metadata");

    my @lists = grep { $_->[0] eq "files" } $drive->requests;
    ok((grep { $_->[1]{q} =~ / or / } @lists), "small folders are read together");
};

subtest "filters and owners" => sub {
    my $drive = sample();
    my(%folders, @order);
    listing($drive, {BackupFilesExclude => ["/Photos", "c.txt"]})->walk("root", visitor(\%folders, \@order));
    is_deeply([paths(\%folders)], [grep { !/Photos|c\.txt/ } @SAMPLE], "excluded items are missing");
    ok(!(grep { /Photos/ } @order), "an excluded folder is not read");
    is_deeply([map { "$_->{path}: $_->{why}" } @{$folders{""}{leftOut}}], ["Photos: excluded"], "but noted");

    $drive->change("f2", ownedByMe => JSON::PP::false)->change("W", ownedByMe => JSON::PP::false);
    %folders = ();
    listing($drive, {}, ownedOnly => 1)->walk("root", visitor(\%folders));
    is_deeply([paths(\%folders)], [grep { $_ ne "Work/b.txt" } @SAMPLE], "only files of others are left out");

    $drive = FakeDrive->new->add("1", "ROOT", "a.txt")->add("2", "ROOT", "a.txt");
    %folders = ();
    listing($drive, {BackupFilesExclude => ["/a.txt"]})->walk("root", visitor(\%folders));
    like($folders{""}{entries}[0]{name}, qr/^a_\w{8}\.txt$/, "excluding one duplicate does not rename the other");
};

subtest "errors" => sub {
    my $refuse = sub {
        my($drive, $path, $param) = @_;
        return if ( ($param->{q} // "") !~ /'P'/ );
        return [403, {error => {message => "No", errors => [{reason => "forbidden"}]}}];
    };
    my %folders;
    ok(listing(sample(before => $refuse))->walk("root", visitor(\%folders)), "a refused folder does not end the run");
    like($folders{Photos}{error}, qr{'/Photos' failed.*No}, "it has an error that names it");
    is_deeply([grep { !/Photos/ } paths(\%folders)], [grep { !/Photos/ } @SAMPLE], "the others are complete");

    my $count   = 0;
    my $listing = listing(sample(before => sub { return ++$count > 4 ? [500, {}] : () }));
    ok(!$listing->walk("root", visitor({})), "a lasting failure ends the run");
    is($listing->{api}->error->{action}, "stop", "and says so");

    my $visits = 0;
    ok(!listing(sample())->walk("root", sub { return ++$visits < 2 }), "the visitor can stop it");
    is($visits, 2, "at once");

    my $nothing = sub {
        my($drive, $path, $param) = @_;
        return [200, {files => []}] if ( ($param->{q} // "") =~ / or / );
        return;
    };
    %folders = ();
    listing(sample(before => $nothing))->walk("root", visitor(\%folders));
    is_deeply([paths(\%folders)], \@SAMPLE, "a group that wrongly finds nothing is read one by one");
};

subtest "unusual trees" => sub {
    my $drive = FakeDrive->new->add("A", "ROOT", "A", "folder")->add("B", "A", "B", "folder")->add("f", "B", "f")
      ->change("A", parents => ["ROOT", "B"]);
    my %folders;
    ok(listing($drive)->walk("root", visitor(\%folders)), "a loop ends");
    is_deeply([paths(\%folders)], [qw(A A/B A/B/f)], "and each folder is there once");
    like($log[0], qr{'A/B/A' is also 'A'}, "with a message");

    $drive = FakeDrive->new;
    $drive->add("K", "ROOT", "Key", "folder", resourceKey => "SECRET1")->add("k", "K", "f");
    %folders = ();
    listing($drive)->walk("root", visitor(\%folders));
    is_deeply([paths(\%folders)], [qw(Key Key/f)], "folder with a resource key");
    is(($drive->requests)[-1][2]{"X-Goog-Drive-Resource-Keys"}, "K/SECRET1", "which is sent");

    $drive = FakeDrive->new->add("o", "ROOT", "old", undef, modifiedTime => "1965-03-01T00:00:00Z");
    %folders = ();
    listing($drive)->walk("root", visitor(\%folders));
    is($folders{""}{entries}[0]{mtime}, -152_668_800, "a date before 1970");
};

subtest "changes during the backup" => sub {
    #
    # When the folder "Work/2024" is read, other things change
    #
    my $during = sub {
        my($change) = @_;
        my $drive = sample(
            pageSize => 100,
            before   => sub {
                my($drive, $path, $param) = @_;
                return if ( ($param->{q} // "") !~ /'W1'/ || $drive->{done}++ );
                $change->($drive);
                return;
            }
        );
        my %folders;
        my $listing = listing($drive);
        my $visit   = visitor(\%folders);
        ok($listing->walk("root", $visit) && $listing->catchUp($visit), "done");
        my %fresh;
        listing($drive)->walk("root", visitor(\%fresh));
        is_deeply([paths(\%folders)], [paths(\%fresh)], "the result is what Drive holds now");
        is_deeply([sort(keys(%folders))], [sort(keys(%fresh))], "and no folder is visited after it is gone");
        return $drive;
    };
    $during->(sub { $_[0]->change("f4", parents => ["P"]) });
    $during->(sub { $_[0]->add("new", "ROOT", "new.txt") });
    $during->(sub { $_[0]->add("N", "ROOT", "New", "folder")->add("n", "N", "n.txt") });
    $during->(sub { $_[0]->change("W", name => "Renamed") });
    $during->(sub { $_[0]->change("W", name => "Renamed")->change("f3", name => "z.txt") });
    $during->(sub { $_[0]->change("W1", parents => ["P"])->add("new", "W1", "new.txt") });
    $during->(sub { $_[0]->change("f2", trashed => JSON::PP::true) });
    $during->(sub { $_[0]->change("W1", trashed => JSON::PP::true)->add("new", "W1", "new.txt") });
    $during->(sub { $_[0]->change("P", parents => ["W1"])->change("p1", name => "y.jpg") });
    $during->(sub { $_[0]->change("W", name => "Photos")->change("P", name => "Work") });

    #
    # Random moves and renames of folders, and new files in them.  Only files
    # that leave a folder that was already read are left out of the test: they
    # are then in both folders, as with rsync.
    #
    my $seed = $ENV{LISTING_SEED} || time();
    srand($seed);
    note("LISTING_SEED=$seed");
    subtest "random changes" => sub {
        for my $round ( 1 .. 150 ) {
            $during->(
                sub {
                    my($drive) = @_;
                    for my $n ( 1 .. 1 + rand(4) ) {
                        my $folder = (qw(W P W1))[rand(3)];
                        my $target = (qw(ROOT W P W1))[rand(4)];
                        my $kind   = int(rand(3));
                        if ( $kind == 0 ) {
                            $drive->add("new$n", $target, "new$n");
                        } elsif ( $kind == 1 ) {
                            $drive->change($folder, name => "name$n");
                        } elsif ( !isInside($drive, $target, $folder) ) {
                            $drive->change($folder, parents => [$target]);
                        }
                    }
                }
            );
        }
    } || diag("LISTING_SEED=$seed");

    my $drive   = sample();
    my $listing = listing($drive);
    $listing->walk("root", visitor({}));
    my $before = $drive->requests;
    $listing->catchUp(visitor({}));
    is($drive->requests - $before, 1, "no changes: one request");
};

subtest "orphans" => sub {
    my $drive = sample();
    my(%folders, $visit);
    my $listing = listing($drive);
    $listing->walk("root", visitor(\%folders));
    ok($listing->walkOrphans(visitor(\%folders)), "no orphans");
    ok(!$folders{"lost+found"}, "no folder for them");

    $drive->add("o1", undef, "lost.txt")->add("O", undef, "Old", "folder")->add("o2", "O", "in.txt");
    $drive->add("s", undef, "not mine.txt", undef, ownedByMe => JSON::PP::false);
    $drive->add("t", undef, "trash.txt", undef, trashed => JSON::PP::true)->add("C", undef, "Laptop", "folder");
    my $run = sub {
        my($conf, %more) = @_;
        %folders = ();
        my $listing = listing($drive, $conf, %more);
        $listing->walk("root", visitor(\%folders)) && $listing->walkOrphans(visitor(\%folders)) || die("failed");
        my($top) = grep { /^lost/ } sort(keys(%folders));
        return defined($top) ? [paths(\%folders, $top)] : undef;
    };
    is_deeply(
        $run->({}, skip => ["C"]),
        ["lost+found/Old", "lost+found/Old/in.txt", "lost+found/lost.txt"],
        "orphans with their contents, without other shares, trash and files of others"
    );
    is($run->({BackupFilesExclude => ["/lost+found"]}), undef, "can be excluded");
    $drive->add("L", "ROOT", "lost+found", "folder");
    is($run->({}, skip => ["C"])->[0], undef, "a real folder of that name keeps it");
    ok($folders{"lost+found_gdrive"}, "and ours gets another");
};

subtest "shortcuts" => sub {
    my $short = sub {
        my($target) = @_;
        return (shortcutDetails => {targetId => $target});
    };
    my $drive = sample();
    $drive->add("s1", "W1", "to file",   "shortcut", $short->("f1"));
    $drive->add("s2", "W1", "to folder", "shortcut", $short->("P"));
    $drive->add("s3", "W1", "to doc",    "shortcut", $short->("d1"));
    $drive->add("s4", "ROOT", "gone",    "shortcut", $short->("none"));
    $drive->add("s5", "ROOT", "theirs",  "shortcut", $short->("x1"));
    $drive->add("s6", "ROOT", "to dup",  "shortcut", $short->("dup"));
    $drive->add("s7", "ROOT", "hidden",  "shortcut", $short->("c1"));
    $drive->add("s8", "ROOT", "trash",   "shortcut", $short->("t1"));
    $drive->add("t1", "W", "t.txt", undef, trashed => JSON::PP::true);
    $drive->add("x1", "ELSEWHERE", "x")->add("dup", "W", "b.txt")->add("c1", "W", "secret");
    my %folders;
    my $listing = listing($drive, {BackupFilesExclude => ["secret"]});
    $listing->walk("root", visitor(\%folders));
    my @links = grep { $_->{kind} eq "link" } map { @{$_->{entries}} } values(%folders);
    is(scalar(@links), 8, "stored as links");
    my $target = $listing->linkTargets(\@links);
    is($target->{s1}, "../../a.txt",     "file");
    is($target->{s2}, "../../Photos",    "folder");
    is($target->{s3}, "Notes.gdoc.docx", "document, by its name in the backup");
    is($target->{s4}, "https://drive.google.com/open?id=none", "target deleted: address");
    is($target->{s5}, "https://drive.google.com/open?id=x1",   "target outside the share: address");
    like($target->{s6}, qr{^Work/b_\w{8}\.txt$}, "duplicate name");
    is($target->{s7}, "https://drive.google.com/open?id=c1", "target not backed up: address");
    is($target->{s8}, "https://drive.google.com/open?id=t1", "target in the trash: address");
    like(join("\n", @log), qr/'gone' can't be found/, "missing target logged");
};

subtest "random trees" => sub {
    my $seed = $ENV{LISTING_SEED} || time();
    srand($seed);
    note("LISTING_SEED=$seed");
    my $wrong = 0;
    for ( 1 .. 60 ) {
        my $drive = FakeDrive->new(pageSize => 1 + int(rand(40)));
        my @folders = ("ROOT");
        my %pathOf = (ROOT => "");
        my @expect;
        for my $n ( 1 .. 1 + rand(300) ) {
            my $parent = $folders[rand(@folders)];
            my $isDir = rand() < 0.4;
            $drive->add("i$n", $parent, "n$n", $isDir ? "folder" : undef);
            $pathOf{"i$n"} = ($pathOf{$parent} eq "" ? "" : "$pathOf{$parent}/") . "n$n";
            push(@folders, "i$n") if ( $isDir );
            push(@expect, $pathOf{"i$n"});
        }
        my %result;
        listing($drive)->walk("root", visitor(\%result));
        $wrong++ if ( join("\n", sort(paths(\%result))) ne join("\n", sort(@expect)) );
    }
    is($wrong, 0, "every item of 60 random drives is found at the right path, once") || diag("LISTING_SEED=$seed");
};
done_testing();
