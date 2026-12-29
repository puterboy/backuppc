#!/usr/bin/perl
#
# Tests of BackupPC::Xfer::GDrive::Names.
#
# Run from the project folder:  prove -l t/names.t
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use Digest::MD5 qw(md5_hex);
use List::Util qw(shuffle);
use BackupPC::Xfer::GDrive::Names;

my $CLASS = "BackupPC::Xfer::GDrive::Names";

sub code { return "_" . substr(md5_hex($_[0]), 0, $_[1] || 8) }

#
# Items are [name, extra fields...]; IDs are id0, id1, ... from old to new
#
sub names
{
    my($conf, @specs) = @_;
    my $n      = 0;
    my @items  = map { my($name, %more) = @$_; {id => "id$n", name => $name, created => 2000 + $n++, %more} } @specs;
    my $nameOf = $CLASS->new($conf)->assign([shuffle(@items)]);
    return [map { $nameOf->{$_->{id}} } @items];
}

sub check
{
    my($what, $conf, $specs, $expect) = @_;
    is_deeply(names($conf, @$specs), $expect, $what);
}

my @DIR = (isDir                => 1);
my @DOC = (exportExt            => "docx");
my @all = (GDriveDuplicateNames => "all");

check("plain names", {}, [["a b.txt"], [".hidden"], ["x", @DIR]], ["a b.txt", ".hidden", "x"]);
check("text becomes bytes", {}, [["\x{263a}.txt"]], ["\xe2\x98\xba.txt"]);
check("slash",              {}, [["AC/DC.mp3"]],    ["AC\xef\xbc\x8fDC.mp3"]);
check("slash, own replacement", {GDriveSlashReplacement => "-"}, [["AC/DC.mp3"]], ["AC-DC.mp3"]);
check("both kinds of slash", {}, [["a/b"],  ["a\x{ff0f}b"]], ["a\xef\xbc\x8fb", "a\xef\xbc\x8fb" . code("id1")]);
check("NUL and newline",     {}, [["a\0b"], ["a\nb"]],       ["a_b",            "a\nb"]);
check(
    "names with a meaning",
    {},
    [["."], ["..", @DIR], [""], ["..."]],
    ["untitled" . code("id0"), "untitled" . code("id1"), "untitled" . code("id2"), "..."]
);

check(
    "duplicates, oldest",
    {},
    [["a.pdf"], ["a.pdf"], ["a.pdf"]],
    ["a.pdf", "a" . code("id1") . ".pdf", "a" . code("id2") . ".pdf"]
);
check(
    "duplicates, all",
    {@all},
    [["a.pdf"], ["a.pdf"], ["b"]],
    ["a" . code("id0") . ".pdf", "a" . code("id1") . ".pdf", "b"]
);
check("file and folder", {}, [["a.b"], ["a.b", @DIR]], ["a.b", "a.b" . code("id1")]);
check(
    "where the code goes",
    {},
    [map { ([$_], [$_]) } ("x.tar.gz", ".profile", "v1. Final report", "a.")],
    [
        "x.tar.gz", "x" . code("id1") . ".tar.gz",
        ".profile",
        ".profile" . code("id3"),
        "v1. Final report",
        "v1. Final report" . code("id5"),
        "a.", "a." . code("id7"),
    ]
);
check("case differs", {}, [["a"], ["A"]], ["a", "A"]);
check("code already taken", {}, [["a"], ["a"], ["a" . code("id1")]], ["a", "a" . code("id1", 9), "a" . code("id1")]);

check(
    "exports", {},
    [["Notes", @DOC], ["Notes.docx"], ["Survey", exportExt => "url"]],
    ["Notes.gdoc.docx", "Notes.docx", "Survey.gdoc.url"]
);
check(
    "no tag",
    {GDriveExportTag => ""},
    [["Notes", @DOC], ["Notes.docx"]],
    ["Notes" . code("id0") . ".docx", "Notes.docx"]
);
check("real file with a tag", {}, [["x", @DOC], ["x.gdoc.docx"]], ["x" . code("id0") . ".gdoc.docx", "x.gdoc.docx"]);
check(
    "real file with a tag, all",
    {@all},
    [["x", @DOC], ["x.gdoc.docx"]],
    ["x" . code("id0") . ".gdoc.docx", "x.gdoc.docx"]
);
check("untitled export", {}, [["", @DOC]], ["untitled.gdoc.docx"]);
check("dots in an export", {}, [["..", @DOC], ["v1.2", @DOC]], ["...gdoc.docx", "v1.2.gdoc.docx"]);

check("folder name at the limit", {}, [["a" x 254, @DIR]], ["a" x 254]);
check("folder name too long",     {}, [["a" x 255, @DIR]], [("a" x 245) . code("id0")]);
check("long file name is kept", {}, [["a" x 300]], ["a" x 300]);
check("percent signs take three bytes", {}, [["%" x 85, @DIR]], [("%" x 81) . code("id0")]);
my $long = names({}, ["\x{263a}" x 100, @DIR])->[0];
ok(utf8::decode($long), "a long name is not cut inside a character");

#
# Whatever the names, the result is unique, complete, valid as a path part,
# and the same for any order of the items
#
srand(1);
my $bad = 0;
for ( 1 .. 3000 ) {
    my @parts = ("a", "a", ".", "/", "\x{ff0f}", ".gdoc", ".docx", "", code("id1"));
    my @specs = map {
        [join("", map { $parts[rand(@parts)] } 1 .. 2), rand() < 0.3 ? @DOC : rand() < 0.3 ? @DIR : ()]
    } 1 .. 8;
    my $conf = {rand() < 0.5 ? @all : (), rand() < 0.3 ? (GDriveExportTag => "") : ()};
    my($one, $two) = (names($conf, @specs), names($conf, @specs));
    my %seen = map { $_ => 1 } grep {defined} @$one;
    $bad++ if ( keys(%seen) != @specs || grep({m{/|^\.{0,2}$}} @$one) || "@$one" ne "@$two" );
}
is($bad, 0, "3000 random folders: unique, usable names that do not depend on the order");

my $names = $CLASS->new({});
is($names->ownFolder("lost+found", {a => "x"}),          "lost+found",        "own folder");
is($names->ownFolder("lost+found", {a => "lost+found"}), "lost+found_gdrive", "own folder, name taken");
is($names->ownFolder(".Trash", {a => ".Trash", b => ".Trash_gdrive"}), ".Trash_gdrive2", "own folder, both taken");

foreach my $conf (
    {GDriveSlashReplacement => ""},
    {GDriveSlashReplacement => "a/b"},
    {GDriveExportTag        => "a/b"},
    {GDriveDuplicateNames   => "newest"}
  ) {
    my($setting) = keys(%$conf);
    ok(!eval { $CLASS->new($conf); 1 }, "invalid $setting refused");
    like($@, qr/\Q$setting\E/, "the message names it");
}
done_testing();
