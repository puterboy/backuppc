#============================================================= -*-perl-*-
#
# BackupPC::Xfer::GDrive::Listing package
#
# DESCRIPTION
#
#   Reads the folders of a Google Drive share, one after the other, and gives
#   the contents of each to a function: what every item is called in the
#   backup, how it is stored, and which items are left out.
#
#   Nothing is downloaded and nothing is written here.  This module knows
#   nothing about the earlier backups or the pool.
#
#   Folders are read a group at a time, and only the contents of one group are
#   in memory.  What stays in memory is the ID and path of every folder.
#
# SYNOPSIS
#
#   my $listing = BackupPC::Xfer::GDrive::Listing->new(
#       api     => $api,        # BackupPC::Xfer::GDrive::API
#       names   => $names,      # BackupPC::Xfer::GDrive::Names
#       formats => $formats,    # BackupPC::Xfer::GDrive::Formats
#       filter  => $filter,     # BackupPC::Xfer::GDrive::Filter
#   );
#   my $visit = sub { my($folder) = @_; ...; return 1 };
#   my $ok =
#        $listing->walk($folderId, $visit)
#     && $listing->walkOrphans($visit)
#     && $listing->catchUp($visit);
#   my $targets = $ok && $listing->linkTargets(\@links);
#   die($api->error->{message}) if ( !$targets );
#
# FOLDERS
#
#   The function gets a hash for each folder, always after the folder that it
#   is in.  It returns true to go on, or false to stop.
#
#     id        Drive ID; undef for a folder that only the backup has
#     path      path in the share, in bytes, without a "/" at the start; ""
#               is the share itself
#     entries   list of the items to back up, sorted by name
#     leftOut   list of the items that are not backed up, each with {why}
#     error     message if Google refused to list the folder.  The lists are
#               then empty, which does not mean that the folder is.
#
#   Each item is a hash:
#
#     id        Drive ID
#     name      name in the backup, in bytes
#     path      path in the share, in bytes
#     kind      "dir", "file", "export", "link" or "address" (see Formats.pm)
#     storage   what Formats.pm says about the item
#     mtime     modification time, in seconds since 1970
#     size      size in bytes, for a file
#     md5       MD5 that Google gives, for a file
#     drive     all the metadata from Google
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

package BackupPC::Xfer::GDrive::Listing;

use strict;
use warnings;

use Time::Local qw(timegm);

#
# How many folders are read in one request
#
use constant GROUP_SIZE => 50;

#
# The folder for items that are in no folder
#
use constant ORPHANS_NAME => "lost+found";

#
# The metadata to get for each item
#
use constant FIELDS => "id,name,mimeType,parents,trashed,md5Checksum,size,createdTime,modifiedTime,webViewLink"
  . ",exportLinks,ownedByMe,owners(emailAddress,displayName),description,starred,folderColorRgb,properties"
  . ",resourceKey,copyRequiresWriterPermission,writersCanShare,capabilities(canDownload)"
  . ",shortcutDetails(targetId,targetMimeType,targetResourceKey)"
  . ",permissions(id,type,role,emailAddress,domain,allowFileDiscovery,expirationTime)";

###########################################################################
# Public methods
###########################################################################

#
# Create the object.  Arguments, besides those shown at the top:
#
#   ownedOnly  true to leave out files that belong to other people
#   skip       list of folder IDs that other shares back up, so that they are
#              not taken for orphans
#   log        function that gets messages
#
sub new
{
    my($class, %args) = @_;

    return bless {
        skip => [],
        log  => sub { },
        %args,
        pathOf   => {},    # path of each folder that was found, by ID
        parentOf => {},    # ID of the folder that it is in
        keyOf    => {},    # resource keys of the folders that need one
        topNames => {},    # names at the top of the share, by ID
    }, $class;
}

#
# Visit a folder and everything in it.
#
# Returns true if all is done.  Otherwise, either the visitor stopped it, or
# $api->error says what is wrong.
#
sub walk
{
    my($listing, $folderId, $visit) = @_;
    my $api = $listing->{api};

    #
    # Changes from here on are found by catchUp()
    #
    $listing->{position} = $api->changePosition // return;
    my $folder = $api->item($folderId, "id,resourceKey") || return;
    $listing->{rootId} = $folder->{id};
    $listing->{pathOf}{$folder->{id}} = "";
    $listing->{keyOf}{$folder->{id}} = $folder->{resourceKey} if ( defined($folder->{resourceKey}) );
    return $listing->_walk([$folder->{id}], $visit);
}

#
# Visit the items you own that are in no folder, as if they were in a folder
# "lost+found".  Drive does not show them, but they use storage.
#
# Call this after walk(), for a share that is all of My Drive.
#
sub walkOrphans
{
    my($listing, $visit) = @_;
    my $api    = $listing->{api};
    my $root   = $api->item("root", "id") || return;
    my %known  = map { $_ => 1 } $root->{id}, $listing->{rootId}, @{$listing->{skip}};
    my $found  = $api->list(
        "Looking for files that are in no folder",
        "'me' in owners and trashed = false",
        "id,parents", keep => sub { !@{$_[0]{parents} || []} && !$known{$_[0]{id}} }
    ) || return;
    return 1 if ( !@$found );

    my @items;
    foreach my $orphan ( @$found ) {
        my $item = $api->item($orphan->{id}, FIELDS);
        if ( $item ) {
            push(@items, $item) if ( !$item->{trashed} && !@{$item->{parents} || []} );
        } elsif ( $api->error->{action} eq "stop" ) {
            return;
        } else {
            $listing->{log}->($api->error->{message});
        }
    }
    my $name = $listing->{names}->ownFolder(ORPHANS_NAME, $listing->{topNames});
    return 1 if ( !@items || $listing->{filter}->excluded($name, 1) );
    my $inside = $listing->_visit({path => $name, items => \@items}, $visit) || return;
    return $listing->_walk($inside, $visit);
}

#
# Visit again the folders that changed since walk() started.
#
# A file that is moved during the backup, from a folder that was not read yet
# to one that was, would otherwise be missing.
#
sub catchUp
{
    my($listing, $visit) = @_;
    my $pathOf = $listing->{pathOf};
    my $changes = $listing->{api}->changesSince($listing->{position}, "id,parents") || return;
    my %changed = map { $_ => 1 }
      grep { defined($pathOf->{$_}) }
      map { @{($_->{file} || {})->{parents} || []} } @$changes;
    return 1 if ( !%changed );

    $listing->{log}->("Reading " . keys(%changed) . " folder(s) again that changed during the backup");
    return $listing->_walk([sort { $pathOf->{$a} cmp $pathOf->{$b} } keys(%changed)], $visit, 1);
}

#
# Find out what shortcuts point to.
#
# $links is a list of items of the kind "link".  Call this last, when the path
# of every folder is known.  Returns a hash by shortcut ID: a path relative to
# the folder of the link if the target is in this share, and otherwise the
# web address of the target.
#
sub linkTargets
{
    my($listing, $links) = @_;
    my $api    = $listing->{api};
    my $pathOf = $listing->{pathOf};
    my(%targetPath, %textOf);

    foreach my $link ( @$links ) {
        my $target = ($link->{drive}{shortcutDetails} || {})->{targetId};
        if ( !defined($target) ) {
            $textOf{$link->{id}} = $link->{drive}{webViewLink} // "";
            next;
        }
        if ( !exists($targetPath{$target}) ) {
            $targetPath{$target} = $pathOf->{$target};
            if ( !defined($targetPath{$target}) ) {
                my $item = $api->item($target, "parents,trashed");
                if ( !$item ) {
                    return if ( $api->error->{action} eq "stop" );
                    $listing->{log}->("The target of shortcut '$link->{path}' can't be found");
                }
                my @parents = $item && !$item->{trashed} ? @{$item->{parents} || []} : ();
                my($parent) = grep { defined($pathOf->{$_}) } @parents;
                if ( defined($parent) ) {
                    #
                    # The name in the backup can depend on the other items
                    # in that folder, so read all of it
                    #
                    my $read = $listing->_readFolders([$parent]) || return;
                    my $folder = $listing->_describe($pathOf->{$parent}, $read->{$parent}{items} || []);
                    $targetPath{$_->{id}} = $_->{path} foreach ( @{$folder->{entries}} );
                }
            }
        }
        $textOf{$link->{id}} =
          defined($targetPath{$target})
          ? _relativePath($link->{path}, $targetPath{$target})
          : "https://drive.google.com/open?id=$target";
    }
    return \%textOf;
}

###########################################################################
# Private functions
###########################################################################

#
# Visit the folders with these IDs, and everything in them.
#
# With $again, a subfolder that was visited before is visited again only if its
# path is new.
#
sub _walk
{
    my($listing, $ids, $visit, $again) = @_;
    my $pathOf = $listing->{pathOf};
    my @queue  = @$ids;
    my %done;

    while ( my @group = splice(@queue, 0, GROUP_SIZE) ) {
        my $read = $listing->_readFolders(\@group) || return;
        my @next;
        foreach my $id ( @group ) {
            #
            # While this group is handled, a folder in it can turn out to be
            # gone, or to have another path
            #
            my $path = $pathOf->{$id};
            next if ( !defined($path) || $done{"$id/$path"}++ );
            my $folders = $listing->_visit({id => $id, path => $path, %{$read->{$id}}}, $visit, $again) || return;
            push(@next, @$folders);
        }

        #
        # These come next, so that the queue stays short
        #
        unshift(@queue, @next);
    }
    return 1;
}

#
# Describe one folder, give it to the visitor, and return a list with the IDs
# of the folders to visit next.  Returns nothing if the visitor wants to stop.
#
sub _visit
{
    my($listing, $read, $visit, $again) = @_;
    my $pathOf = $listing->{pathOf};
    my $folder = {id => $read->{id}, path => $read->{path}, entries => [], leftOut => []};

    if ( defined($read->{error}) ) {
        $folder->{error} = $read->{error};
        return $visit->($folder) ? [] : undef;
    }
    my $described = $listing->_describe($read->{path}, $read->{items});
    $folder->{leftOut}   = $described->{leftOut};
    $listing->{topNames} = $described->{nameOf} if ( $read->{path} eq "" );

    #
    # Old items can be in several folders, and a folder could even be inside
    # itself.  Use the first place only.
    #
    foreach my $entry ( @{$described->{entries}} ) {
        my $before = $entry->{kind} eq "dir" && !$again ? $pathOf->{$entry->{id}} : undef;
        if ( defined($before) ) {
            $listing->{log}->("Folder '$entry->{path}' is also '$before', where it is backed up");
            push(@{$folder->{leftOut}}, {%$entry, why => "it is also '$before'"});
        } else {
            push(@{$folder->{entries}}, $entry);
        }
    }

    my @subfolders = grep { $_->{kind} eq "dir" } @{$folder->{entries}};
    my @next       = $again ? $listing->_forgetMoved($folder->{id}, \@subfolders) : ();
    foreach my $entry ( @subfolders ) {
        my $id = $entry->{id};
        next if ( defined($pathOf->{$id}) );
        $pathOf->{$id}            = $entry->{path};
        $listing->{parentOf}{$id} = $folder->{id};
        $listing->{keyOf}{$id}    = $entry->{drive}{resourceKey} if ( defined($entry->{drive}{resourceKey}) );
        push(@next, $id);
    }
    return $visit->($folder) ? \@next : undef;
}

#
# Before the subfolders of a folder are visited again, forget those that were
# renamed, or that were moved into or out of it during the backup.  Everything
# inside them has another path now, too.
#
# Returns the IDs of the folders they came from.  Those must be read again,
# because they no longer hold them.
#
sub _forgetMoved
{
    my($listing, $id, $subfolders) = @_;
    my($pathOf, $parentOf) = @$listing{qw(pathOf parentOf)};
    my %isHere = map { $_->{id} => 1 } @$subfolders;
    my @left   = grep { defined($parentOf->{$_}) && $parentOf->{$_} eq $id && !$isHere{$_} } keys(%$parentOf);
    my @moved  = grep { defined($pathOf->{$_->{id}}) && $pathOf->{$_->{id}} ne $_->{path} } @$subfolders;
    my @from   = grep { defined && $_ ne $id } map { $parentOf->{$_->{id}} } @moved;

    $listing->_forget(@left, map { $_->{id} } @moved);
    return @from;
}

#
# Forget the paths of these folders and of all folders inside them
#
sub _forget
{
    my($listing, @ids) = @_;
    my($pathOf, $parentOf) = @$listing{qw(pathOf parentOf)};
    return if ( !@ids );

    my %inside;
    foreach my $id ( keys(%$parentOf) ) {
        push(@{$inside{$parentOf->{$id}}}, $id) if ( defined($parentOf->{$id}) );
    }
    while ( defined(my $id = shift(@ids)) ) {
        delete($pathOf->{$id});
        delete($parentOf->{$id});
        push(@ids, @{delete($inside{$id}) || []});
    }
    return;
}

#
# Choose the names of the items in a folder, and decide which to leave out.
#
# Returns {entries => [...], leftOut => [...], nameOf => {...}}
#
sub _describe
{
    my($listing, $path, $items) = @_;
    my(@entries, @leftOut, @toName, %storage);

    foreach my $item ( @$items ) {
        my $storage = $storage{$item->{id}} = $listing->{formats}->storage($item->{mimeType});
        push(
            @toName,
            {
                id        => $item->{id},
                name      => $item->{name},
                created   => $item->{createdTime},
                isDir     => $storage->{kind} eq "dir",
                exportExt => $storage->{ext},
            }
        );
    }

    #
    # Items that are left out get a name too.  Otherwise, a changed exclude
    # setting could rename other files.
    #
    my $nameOf = $listing->{names}->assign(\@toName);
    foreach my $item ( sort { $nameOf->{$a->{id}} cmp $nameOf->{$b->{id}} } @$items ) {
        my $storage = $storage{$item->{id}};
        my $name    = $nameOf->{$item->{id}};
        my $entry   = {
            id      => $item->{id},
            name    => $name,
            path    => $path eq "" ? $name : "$path/$name",
            kind    => $storage->{kind},
            storage => $storage,
            mtime   => _seconds($item->{modifiedTime}),
            drive   => $item,
            $storage->{kind} eq "file" ? (size => $item->{size}, md5 => $item->{md5Checksum}) : (),
        };
        my $isDir = $storage->{kind} eq "dir";
        my $why =
            $listing->{filter}->excluded($entry->{path}, $isDir)    ? "excluded"
          : $listing->{ownedOnly} && !$isDir && !$item->{ownedByMe} ? "it belongs to someone else"
          :                                                           undef;
        if ( defined($why) ) {
            push(@leftOut, {%$entry, why => $why});
        } else {
            push(@entries, $entry);
        }
    }
    return {entries => \@entries, leftOut => \@leftOut, nameOf => $nameOf};
}

#
# Read the contents of some folders.
#
# Returns a hash by folder ID of {items => [...]}, or {error => message} for a
# folder that Google refuses to list.  Returns nothing if the run must stop.
#
sub _readFolders
{
    my($listing, $ids) = @_;
    my $api = $listing->{api};
    my %wanted = map { $_ => {items => []} } @$ids;
    my %keys = map { $_ => $listing->{keyOf}{$_} } grep { defined($listing->{keyOf}{$_}) } @$ids;
    my $what =
      @$ids == 1 ? "Listing Drive folder '/" . ($listing->{pathOf}{$ids->[0]} // "") . "'" : "Listing Drive folders";

    my $items = $api->list(
        $what,
        "(" . join(" or ", map { $api->can("quote")->($_) . " in parents" } @$ids) . ") and trashed = false",
        FIELDS, resourceKeys => \%keys
    );
    return if ( !$items && $api->error->{action} eq "stop" );

    #
    # If Google refuses a group, one folder is to blame.  It can also wrongly
    # find nothing at all for a group, as rclone's authors noticed.
    #
    if ( @$ids > 1 && (!$items || !@$items) ) {
        foreach my $id ( @$ids ) {
            my $read = $listing->_readFolders([$id]) || return;
            $wanted{$id} = $read->{$id};
        }
        return \%wanted;
    }
    return {$ids->[0] => {error => $api->error->{message}}} if ( !$items );

    foreach my $item ( @$items ) {
        push(@{$wanted{$_}{items}}, $item) foreach ( grep { $wanted{$_} } @{$item->{parents} || []} );
    }
    return \%wanted;
}

#
# Convert a time like 2024-01-31T12:00:00.123Z to seconds since 1970
#
sub _seconds
{
    my($time) = @_;

    my($year, $month, $day, $hour, $min, $sec) = ($time // "") =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)/
      or return 0;
    return timegm($sec, $min, $hour, $day, $month - 1, $year);
}

#
# Return the path of the folder that an item is in
#
sub _parentPath
{
    my($path) = @_;

    return $path =~ m{^(.*)/} ? $1 : "";
}

#
# Return the path to $target as seen from the folder of $link
#
sub _relativePath
{
    my($link, $target) = @_;
    my @from = split(m{/}, _parentPath($link));
    my @to   = split(m{/}, $target);

    while ( @from && @to && $from[0] eq $to[0] ) {
        shift(@from);
        shift(@to);
    }
    return join("/", ("..") x @from, @to) || ".";
}

1;
