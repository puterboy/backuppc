#!/usr/bin/perl
#
# Check that the BackupFilesOnly and BackupFilesExclude settings of this
# server's own hosts select the same files as with the real rsync.
#
# For each share, a small tree is made from the patterns themselves: paths
# that match them, and paths that nearly do.  The config files are only read.
#
# Run from the project folder:  prove -l t/filter-hosts.t
#
# BPC_CONF_DIR is the BackupPC config folder (default /etc/backuppc).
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

my $CONF_DIR = $ENV{BPC_CONF_DIR} || "/etc/backuppc";
my @files = grep { -f && !-l && -r } glob("$CONF_DIR/config.pl $CONF_DIR/pc/*.pl");
plan(skip_all => "rsync is not installed")          if ( !haveRsync() );
plan(skip_all => "no readable config in $CONF_DIR") if ( !@files );

my $top = tempdir(CLEANUP => 1);
mkdir("$top/empty") || die($!);

#
# Read the settings of one config file, which is Perl code that sets %Conf
#
sub readConf
{
    my($file) = @_;
    our %Conf = ();
    no warnings;
    defined(do $file) || $@ && die("$file: $@");
    return {map { $_ => $Conf{$_} } qw(BackupFilesOnly BackupFilesExclude)};
}

#
# Create a file, and return without error if something is in the way
#
sub makeFile
{
    my($src, $path) = @_;
    my($dir) = "$src/$path" =~ m{(.*)/};
    make_path($dir, {error => \my $err});
    return if ( @$err || -e "$src/$path" );
    open(my $fh, ">", "$src/$path") || return;
    close($fh);
}

sub makeTree
{
    my($src, @patterns) = @_;
    foreach my $pattern ( @patterns ) {
        (my $path = $pattern) =~ s{^/+|/+$}{}g;
        foreach my $star ( "", "x", ".y z" ) {
            (my $match = $path) =~ s/\*+/$star/g;
            $match =~ s{//+}{/}g;
            $match =~ s{^/|/$}{}g;
            next if ( $match eq "" );
            my($parent) = $match =~ m{(.*)/};
            $parent = defined($parent) ? "$parent/" : "";
            makeFile($src, $_)
              foreach ("$match/in/side", "deep/er/$match", "$match.not", "not$match", "${parent}other",
                "deep/$match/f");
        }
    }
    my %isDir;
    foreach my $path ( split(/\0/, `cd '$src' && find . -mindepth 1 -print0`) ) {
        $isDir{substr($path, 2)} = -d "$src/$path" ? 1 : 0;
    }
    return \%isDir;
}

#
# The arguments that BackupPC::Xfer::Rsync makes from the settings
#
sub rsyncArgs
{
    my($only, $exclude) = @_;
    my(@inc, @exc, %seen);
    foreach my $entry ( @$only ) {
        (my $file = "/$entry") =~ s{//+}{/}g;
        $file =~ s{(.)/$}{$1};
        my $dir = "";
        foreach my $part ( grep { $_ ne "" } split(m{/}, $file) ) {
            push(@exc, "--exclude=$dir/*") if ( !$seen{$dir}++ );
            $dir .= "/$part";
            push(@inc, "--include=$dir");
        }
    }
    return (@inc, @exc, map {"--exclude=$_"} @$exclude);
}

sub listFor
{
    my($value, $share) = @_;
    $value = $value->{$share} // $value->{'*'} if ( ref($value) eq "HASH" );
    return ref($value) eq "ARRAY" ? @$value : defined($value) ? ($value) : ();
}

my $count = 0;
foreach my $file ( @files ) {
    my $conf = readConf($file);
    my %shares = map { $_ => 1 } map { ref($_) eq "HASH" ? keys(%$_) : "any" } grep {defined} values(%$conf);
    foreach my $share ( sort(keys(%shares)) ) {
        my @only    = listFor($conf->{BackupFilesOnly},    $share);
        my @exclude = listFor($conf->{BackupFilesExclude}, $share);
        next if ( !@only && !@exclude );

        my $src = "$top/" . ++$count;
        my $isDir = makeTree($src, @only, @exclude);
        my($filter, $err) = BackupPC::Xfer::GDrive::Filter->fromConf($conf, $share);
        is($err, undef, "$file, share '$share': settings accepted");
        my $got = moduleList($filter, $isDir);
        is_deeply(
            $got,
            rsyncList($src, "$top/empty", rsyncArgs(\@only, \@exclude)),
            "$file, share '$share': same " . scalar(@$got) . " of " . keys(%$isDir) . " files"
        );
        cmp_ok(scalar(@$got), "<", scalar(keys(%$isDir)), "$file, share '$share': something is excluded");
    }
}
ok($count, "tested $count shares");
done_testing();
