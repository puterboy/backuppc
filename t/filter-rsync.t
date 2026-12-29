#!/usr/bin/perl
#
# Compare BackupPC::Xfer::GDrive::Filter with the real rsync.
#
# Random rules are given both to rsync (as a dry run on a small local tree)
# and to the module, and both must select exactly the same files.
#
# Run from the project folder:  prove -l t/filter-rsync.t
#
# FILTER_ROUNDS sets the number of rule lists (default 2000), and FILTER_SEED
# repeats an earlier run.
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use lib "t/lib";
use RsyncCompare qw(haveRsync rsyncList moduleList);
use BackupPC::Xfer::GDrive::Filter;

plan(skip_all => "rsync is not installed") if ( !haveRsync() );

my $ROUNDS = $ENV{FILTER_ROUNDS} || 2000;
my $SEED   = $ENV{FILTER_SEED}   || time();
srand($SEED);
diag("FILTER_SEED=$SEED FILTER_ROUNDS=$ROUNDS");

#
# Few and short names, so that random patterns often match.  The parts of
# the patterns are chosen to reach every branch of the matcher.
#
my @NAMES = ("a", "b", "ab", "A", "a.b", "a b", "\xc3\xa9", "[", "]", "a-", "*", "?", "\\", "+ a", "!", "#");
my @PIECES = (
    "a",           "a",            "b",        "b",       "ab",    "A",
    ".",           " ",            "\xc3\xa9", "/",       "/",     "/",
    "*",           "*",            "**",       "**",      "***",   "?",
    "-",           "!",            "\\",       "\\*",     "[",     "]",
    "[ab]",        "[!a]",         "[^b]",     "[a-b]",   "[]a]",  "[a-]",
    "[[:alpha:]]", "[[:upper:]b]", "[:a]",     "[[:x:]]", "[a/b]", "[\\]a]",
    "[+--]",       "[a-\\b]",      "[!-~]",
);

my $top = tempdir(CLEANUP => 1);
my %isDir;
makeTree("$top/src", "", 1);
mkdir("$top/empty") || die($!);

sub pick { return $_[rand(@_)] }

#
# Create a tree three levels deep, with files and folders
#
sub makeTree
{
    my($dir, $rel, $level) = @_;
    make_path($dir);
    foreach my $name ( $level == 1 ? @NAMES : map({ pick(@NAMES) } 1 .. 4) ) {
        next if ( -e "$dir/$name" );
        $isDir{"$rel$name"} = $level < 3 && rand() < 0.6 ? 1 : 0;
        if ( $isDir{"$rel$name"} ) {
            makeTree("$dir/$name", "$rel$name/", $level + 1);
        } else {
            open(my $fh, ">", "$dir/$name") || die("$dir/$name: $!");
            close($fh);
        }
    }
}

sub randomPattern
{
    my $pattern = join("", map { pick(@PIECES) } 1 .. 1 + rand(5));
    $pattern = "/$pattern" if ( rand() < 0.2 );
    $pattern .= pick("/", "/*", "/**", "/***") if ( rand() < 0.2 );
    return $pattern;
}

my($failed, $selective) = (0, 0);
for ( my $round = 0 ; $round < $ROUNDS && $failed < 10 ; $round++ ) {
    my $filter = BackupPC::Xfer::GDrive::Filter->new("$top/src");
    my(@args, $rejected);
    for ( 1 .. 1 + rand(4) ) {
        my $pattern = randomPattern();
        if ( rand() < 0.3 ) {
            my $rule = pick("-", "+", "-!", "+!", "-/", "H", "S", "exclude,!", "include") . pick(" ", "_") . $pattern;
            push(@args, "--filter=$rule");
            eval { $filter->addFilterRule($rule); 1 } || ($rejected = $@);
        } else {
            my $include = rand() < 0.3;
            $pattern = pick("+ ", "- ") . $pattern if ( rand() < 0.1 );
            push(@args, ($include ? "--include=" : "--exclude=") . $pattern);
            eval { $filter->addPattern($pattern, $include); 1 } || ($rejected = $@);
        }
    }
    my $expect = rsyncList("$top/src", "$top/empty", @args);
    my $got = defined($rejected) ? undef : moduleList($filter, \%isDir);
    $selective++ if ( defined($expect) && @$expect && @$expect < keys(%isDir) );
    next if ( defined($expect) ? defined($got) && "@$expect" eq "@$got" : !defined($got) );
    $failed++;
    is_deeply($got, $expect, "same files with: " . join(" ", map {"'$_'"} @args));
}
is($failed, 0, "no difference in $ROUNDS random rule lists");
cmp_ok($selective, ">", $ROUNDS / 4, "the rules were a real test: $selective lists excluded some files but not all");
done_testing();
