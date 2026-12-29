#============================================================= -*-perl-*-
#
# BackupPC::Xfer::GDrive::Names package
#
# DESCRIPTION
#
#   Chooses the names that Google Drive items get in the backup.
#
#   Drive allows names that a path cannot hold, such as "AC/DC" and "..", and
#   several items with the same name in one folder.  This module changes such
#   names as little as possible, and always in the same way, so that an item
#   keeps its name from one backup to the next.
#
#   A changed name gets a code made from the item's Drive ID.  The original
#   name and the ID are kept in extended attributes, and restore uses those,
#   so no changed name ever reaches Drive.
#
#   This module uses no network and nothing from BackupPC, so it can be
#   tested by itself.
#
# SYNOPSIS
#
#   my $names = BackupPC::Xfer::GDrive::Names->new($conf);
#   my $nameOf = $names->assign([
#       {id => "1a", name => "a.pdf",  created => "2020-01-01T00:00:00.000Z"},
#       {id => "1b", name => "a.pdf",  created => "2021-01-01T00:00:00.000Z"},
#       {id => "1c", name => "Budget", created => "...", exportExt => "xlsx"},
#       {id => "1d", name => "Work",   created => "...", isDir => 1},
#   ]);
#   # {"1a" => "a.pdf", "1b" => "a_7e74da6f.pdf",
#   #  "1c" => "Budget.gdoc.xlsx", "1d" => "Work"}
#
# AUTHOR
#   Jeff Kosowsky
#
# COPYRIGHT
#   Copyright (C) 2026  Jeff Kosowsky
#
#   This program is free software: you can redistribute it and/or modify
#   it under the terms of the GNU General Public License as published by
#   the Free Software Foundation, either version 3 of the License, or
#   (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#   GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
#========================================================================

package BackupPC::Xfer::GDrive::Names;

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);

#
# The number of digits in a code.  It grows only if a name is still taken.
#
use constant CODE_LEN => 8;

#
# The longest folder name, in bytes, as stored in the backup.  BackupPC adds
# an "f" in front of each name, and filesystems allow 255 bytes in all.
#
use constant MAX_DIR_LEN => 254;

#
# Wide "/", U+FF0F, in UTF-8
#
use constant WIDE_SLASH => "\xef\xbc\x8f";

###########################################################################
# Public methods
###########################################################################

#
# Create the object from the host's settings:
#
#   GDriveSlashReplacement  what replaces "/" in a name
#   GDriveExportTag         tag in the names of exported Google documents
#   GDriveDuplicateNames    "oldest" or "all": which duplicates get a code
#
# Dies with a message if a setting is invalid.
#
sub new
{
    my($class, $conf) = @_;
    my $names = bless {
        slash => _bytes($conf->{GDriveSlashReplacement} // WIDE_SLASH),
        tag   => _bytes($conf->{GDriveExportTag}        // "gdoc"),
        duplicates => $conf->{GDriveDuplicateNames} // "oldest",
    }, $class;

    die("\$Conf{GDriveSlashReplacement} must be text without '/', and not empty\n")
      if ( $names->{slash} eq "" || $names->{slash} =~ m{[/\0]} );
    die("\$Conf{GDriveExportTag} must be text without '/'\n") if ( $names->{tag} =~ m{[/\0]} );
    die("\$Conf{GDriveDuplicateNames} must be 'oldest' or 'all', not '$names->{duplicates}'\n")
      if ( $names->{duplicates} !~ /^(?:oldest|all)$/ );
    return $names;
}

#
# Choose a unique name for every item in one folder.
#
# $items is a list of hashes:
#
#   id         Drive ID
#   name       name in Drive, as text or as UTF-8 bytes
#   created    creation time as Drive gives it, which sorts as text
#   isDir      true for a folder
#   exportExt  for an item that is stored in another format: the extension,
#              such as "docx" for a Google Doc, or "url" for a web link
#
# Returns a hash of names by ID.  Names are UTF-8 bytes, ready to store.
#
# The result does not depend on the order of the list, because Drive does
# not promise one.
#
sub assign
{
    my($names, $items) = @_;
    my(%wantedBy, %nameOf, %taken);

    #
    # Real items come before exports, which can lose their name to a real
    # file, and then the oldest comes first
    #
    my @sorted = sort {
             !!$a->{exportExt} <=> !!$b->{exportExt}
          || ($a->{created} // "") cmp($b->{created} // "")
          || $a->{id} cmp $b->{id}
    } @$items;

    foreach my $item ( @sorted ) {
        my($stem, $ext) = $names->_split($item);
        push(@{$wantedBy{"$stem$ext"}}, {id => $item->{id}, stem => $stem, ext => $ext, item => $item});
    }

    #
    # Settle every plain name first, so that a name with a code can never
    # take the plain name of another item
    #
    my @needCode;
    foreach my $wanted ( sort(keys(%wantedBy)) ) {
        my @claims = @{$wantedBy{$wanted}};
        my $first  = $claims[0]{item};
        my $rivals = grep { !$_->{item}{exportExt} == !$first->{exportExt} } @claims;
        if ( !_mustChange($wanted, $first) && ($rivals == 1 || $names->{duplicates} eq "oldest") ) {
            $nameOf{shift(@claims)->{id}} = $wanted;
        }
        $taken{$wanted} = 1;
        push(@needCode, @claims);
    }
    foreach my $claim ( @needCode ) {
        my $name = _withCode($claim, \%taken);
        $taken{$name} = 1;
        $nameOf{$claim->{id}} = $name;
    }
    return \%nameOf;
}

#
# Choose the name of a folder that the module itself adds at the top of a
# share, such as "lost+found".
#
# A real item keeps its name, and ours becomes "lost+found_gdrive".  $nameOf
# is the result of assign() for the top folder.
#
sub ownFolder
{
    my($names, $wanted, $nameOf) = @_;
    my %taken = map { $_ => 1 } values(%$nameOf);
    my $name = $wanted;

    for ( my $n = 1 ; $taken{$name} ; $n++ ) {
        $name = $n == 1 ? "${wanted}_gdrive" : "${wanted}_gdrive$n";
    }
    return $name;
}

###########################################################################
# Private functions
###########################################################################

#
# Return the string as UTF-8 bytes
#
sub _bytes
{
    my($str) = @_;

    utf8::encode($str) if ( utf8::is_utf8($str) );
    return $str;
}

#
# Make an item's name safe to store, and split it where a code would go.
#
# Returns the part before the code and the part after it.  The second is the
# extension, and for an export also the tag: "Notes" and ".gdoc.docx".
#
sub _split
{
    my($names, $item) = @_;
    my $name = _bytes($item->{name} // "");

    $name =~ s{/}{$names->{slash}}g;
    $name =~ tr{\0}{_};

    if ( $item->{exportExt} ) {
        $name = "untitled" if ( $name eq "" );
        my $tag = $names->{tag} eq "" ? "" : ".$names->{tag}";
        return ($name, "$tag.$item->{exportExt}");
    }

    #
    # An extension is short and has no spaces, so that "v1. Final report"
    # has none.  "x.tar.gz" has ".tar.gz".
    #
    return ($1, $2) if ( !$item->{isDir} && $name =~ /^(.*?[^.].*?)((?:\.tar)?\.[A-Za-z0-9]{1,10})$/s );
    return ($name, "");
}

#
# Return true if no item can have this name in a backup
#
sub _mustChange
{
    my($name, $item) = @_;

    return 1 if ( $name =~ /^\.{0,2}$/ );
    return $item->{isDir} && _dirLen($name) > MAX_DIR_LEN;
}

#
# The length of a folder's name in the backup, where BackupPC stores these
# four characters as three
#
sub _dirLen
{
    my($name) = @_;

    return length($name) + 2 * ($name =~ tr{%/\n\r}{});
}

#
# Return the name with a code: "Notes_1a2b3c4d.pdf"
#
sub _withCode
{
    my($claim, $taken) = @_;
    my($stem,  $ext)   = @$claim{qw(stem ext)};
    my $digits = md5_hex($claim->{id});

    $stem = "untitled" if ( "$stem$ext" =~ /^\.{0,2}$/ );
    foreach my $len ( CODE_LEN .. length($digits) ) {
        my $code = "_" . substr($digits, 0, $len);
        my $name = ($claim->{item}{isDir} ? _shorten($stem, MAX_DIR_LEN - length($code)) : $stem) . $code . $ext;
        return $name if ( !$taken->{$name} );
    }
    die("Can't find a unique name for Drive item $claim->{id}\n");    # needs 25 names made to collide
}

#
# Shorten a folder's name to at most $max bytes, without cutting a UTF-8
# character in two
#
sub _shorten
{
    my($name, $max) = @_;

    while ( _dirLen($name) > $max ) {
        $name =~ s/(?:[\xc0-\xff][\x80-\xbf]*|.)\z//s;
    }
    return $name;
}

1;
