#!/usr/bin/perl
#
# Tests of BackupPC::Xfer::GDrive::Filter against results worked out by hand.
# t/filter-rsync.t compares it with the real rsync.
#
# Run from the project folder:  prove -l t/filter.t
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use BackupPC::Xfer::GDrive::Filter;

binmode(Test::More->builder->$_, ":utf8") foreach ( qw(output failure_output) );

my $CLASS = "BackupPC::Xfer::GDrive::Filter";

#
# Build a filter from settings for the share "s"; fails the test on an error
#
sub filter
{
    my($conf, $rootPath) = @_;
    my($filter, $err) = $CLASS->fromConf($conf, "s", $rootPath);
    is($err, undef, "settings accepted");
    return $filter;
}

#
# Check which paths are excluded.  A path that ends in "/" is a folder.
#
sub checkPaths
{
    my($what, $filter, $excluded, $included) = @_;
    foreach my $path ( @$excluded, @$included ) {
        (my $name = $path) =~ s{/$}{};
        my $expect = grep({ $_ eq $path } @$excluded) ? 1 : 0;
        is($filter->excluded($name, $path =~ m{/$}) ? 1 : 0, $expect, "$what: $path " . ($expect ? "out" : "in"));
    }
}

sub excludes
{
    my($patterns, $excluded, $included) = @_;
    checkPaths("@$patterns", filter({BackupFilesExclude => $patterns}), $excluded, $included);
}

subtest "patterns" => sub {
    excludes(["/Photos/tmp"], ["Photos/tmp/"], ["x/Photos/tmp/", "Photos/tmp2", "Photos/"]);
    excludes(["*.iso"],     ["a.iso",     "x/y/a.iso"],   ["a.ISO",      "a.iso.txt"]);
    excludes(["cache/tmp"], ["cache/tmp", "x/cache/tmp"], ["xcache/tmp", "tmp"]);
    excludes(["tmp/"],      ["tmp/",      "x/tmp/"],      ["tmp"]);
    excludes(["**/tmp"],    ["tmp",       "a/b/tmp"],     ["atmp"]);
    excludes(["a/**"],      ["a/b",       "x/a/b/c"],     ["a/",         "ba/c"]);
    excludes(["cache/***"], ["cache/",    "cache/x"],     ["cache",      "xcache/x"]);
    excludes(["*.nobackups/*"], ["d.nobackups/k", "x/d.nobackups/k"], ["d.nobackups/"]);
    excludes(["/Phone Backup*/*"], ["Phone Backup 1/x"], ["Phone Backup 1/", "x/Phone Backup/x"]);
    excludes(["?.txt"],            ["e.txt"],            ["\xc3\xa9.txt",    ".txt"]);
    excludes(["caf\x{e9}\x{263a}"], ["caf\xc3\xa9\xe2\x98\xba"], ["caf"]);
};

subtest "sets and escapes" => sub {
    excludes(["w[1].t"],     ["w1.t"],   ["w[1].t"]);
    excludes(["w\\[1\\].t"], ["w[1].t"], ["w1.t"]);
    excludes(["[]a]"],   ["]", "a"], ["b"]);
    excludes(["[!a-c]"], ["d", "-"], ["a", "b", "c"]);
    excludes(["[a-]"],   ["a", "-"], ["b"]);
    excludes(["[[:upper:]]*"], ["Abc"], ["abc"]);
    excludes(["[[:nosuch:]]"], [], ["n", "["]);
    excludes(["[ab"],          [], ["a", "[ab"]);
    excludes(["a\\b"], ["a\\b"], ["ab"]);
};

subtest "order and prefixes" => sub {
    excludes(["+ keep.iso", "*.iso"], ["a.iso"], ["keep.iso"]);
    excludes(["*.iso", "+ keep.iso"], ["a.iso", "keep.iso"], []);
    excludes(["*.iso", "!", "/tmp"], ["tmp/"], ["a.iso"]);
    excludes(["!x"], ["!x"], ["x"]);
};

subtest "BackupFilesOnly" => sub {
    my $only = filter({BackupFilesOnly => ["music", "/home/craig/"], BackupFilesExclude => ["*.tmp"]});
    checkPaths("only", $only, ["x", "home/bob/", "home/craig/a.tmp"], ["music/", "music/a", "home/", "home/craig/"]);
    is(scalar($only->configWarnings), 0, "nothing to warn about");

    checkPaths("everything", filter({BackupFilesOnly => "/"}), [], ["a", "b/c"]);

    my $overlap = filter({BackupFilesOnly => ["/a", "/a/b"]});
    checkPaths("overlap", $overlap, ["a/x"], ["a/", "a/b/"]);
    like(($overlap->configWarnings)[0], qr{lists both '/a'}, "overlap gives a warning");
};

subtest "settings by share" => sub {
    checkPaths("own entry", filter({BackupFilesExclude => {"s" => ["a"], "*" => ["b"]}}), ["a"], ["b"]);
    checkPaths("default",   filter({BackupFilesExclude => {"t" => ["a"], "*" => "b"}}),   ["b"], ["a"]);
    checkPaths("none", filter({BackupFilesExclude => {"t" => ["a"]}}), [], ["a"]);
    checkPaths("unset", filter({BackupFilesExclude => undef}), [], ["a"]);
};

subtest "GDriveFilter" => sub {
    checkPaths("comes first", filter({GDriveFilter => ["+ a.iso"], BackupFilesExclude => ["*.iso"]}),
        ["b.iso"], ["a.iso"]);
    checkPaths("long names", filter({GDriveFilter => ["include a.iso", "exclude *.iso"]}), ["b.iso"], ["a.iso"]);
    checkPaths("hide, show", filter({GDriveFilter => ["S a.iso",       "hide *.iso"]}),    ["b.iso"], ["a.iso"]);
    checkPaths("negated", filter({GDriveFilter => ["-! *.txt"]}), ["a.iso"], ["a.txt"]);
    checkPaths("full path", filter({GDriveFilter => ["-/ /Work/x"]}, "/Work"), ["x"], ["Work/x"]);

    my $dir = tempdir(CLEANUP => 1);
    open(my $fh, ">", "$dir/rules") || die($!);
    print($fh "# comment\n\n; comment\n+ a.iso\n- *.iso\n");
    close($fh);
    open($fh, ">", "$dir/loop") || die($!);
    print($fh "merge $dir/loop\n");
    close($fh);
    checkPaths("merge", filter({GDriveFilter => ["merge $dir/rules"]}), ["b.iso"],   ["a.iso"]);
    checkPaths("list",  filter({GDriveFilter => [".- $dir/rules"]}),    ["- *.iso"], ["b.iso"]);

    my %invalid = (
        "nonsense"        => qr/Unknown filter rule/,
        "-x a"            => qr/Modifier not supported/,
        "- "              => qr/Pattern missing/,
        "! a"             => qr/Unexpected text/,
        ": .rsync-filter" => qr/not supported for Google Drive/,
        "protect a"       => qr/not supported for Google Drive/,
        "merge $dir/none" => qr/Can't open filter file/,
        "merge rules"     => qr/must start with/,
        "merge $dir/loop" => qr/nested too deeply/,
    );
    foreach my $rule ( sort(keys(%invalid)) ) {
        my($filter, $err) = $CLASS->fromConf({GDriveFilter => $rule}, "s");
        ok(!defined($filter), "no filter for '$rule'");
        like($err, $invalid{$rule}, "message for '$rule'");
    }
};

done_testing();
