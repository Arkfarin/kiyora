// GENERATED CODE - DO NOT MODIFY BY HAND
// coverage:ignore-file
// ignore_for_file: type=lint, type=warning, deprecated_member_use, deprecated_member_use_from_same_package
// ignore_for_file: unused_element, deprecated_member_use, deprecated_member_use_from_same_package, use_function_type_syntax_for_parameters, unnecessary_const, avoid_init_to_null, invalid_override_different_default_values_named, prefer_expression_function_bodies, annotate_overrides, invalid_annotation_target, unnecessary_question_mark

part of 'offline.dart';

// **************************************************************************
// FreezedGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
T _$identity<T>(T value) => value;
/// @nodoc
mixin _$DownloadCollection {





@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is DownloadCollection);
}


@override
int get hashCode => runtimeType.hashCode;

@override
String toString() {
    return 'DownloadCollection()';
}


}

/// @nodoc
class $DownloadCollectionCopyWith<$Res>  {
$DownloadCollectionCopyWith(DownloadCollection _, $Res Function(DownloadCollection) __);
}


/// Adds pattern-matching-related methods to [DownloadCollection].
extension DownloadCollectionPatterns on DownloadCollection {
/// A variant of `map` that fallback to returning `orElse`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeMap<TResult extends Object?>({TResult Function( DownloadCollection_Playlist value)?  playlist,TResult Function( DownloadCollection_Catalog value)?  catalog,TResult Function( DownloadCollection_Favorites value)?  favorites,TResult Function( DownloadCollection_Library value)?  library_,required TResult orElse(),}){
final _that = this;
switch (_that) {
case DownloadCollection_Playlist() when playlist != null:
return playlist(_that);case DownloadCollection_Catalog() when catalog != null:
return catalog(_that);case DownloadCollection_Favorites() when favorites != null:
return favorites(_that);case DownloadCollection_Library() when library_ != null:
return library_(_that);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// Callbacks receives the raw object, upcasted.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case final Subclass2 value:
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult map<TResult extends Object?>({required TResult Function( DownloadCollection_Playlist value)  playlist,required TResult Function( DownloadCollection_Catalog value)  catalog,required TResult Function( DownloadCollection_Favorites value)  favorites,required TResult Function( DownloadCollection_Library value)  library_,}){
final _that = this;
switch (_that) {
case DownloadCollection_Playlist():
return playlist(_that);case DownloadCollection_Catalog():
return catalog(_that);case DownloadCollection_Favorites():
return favorites(_that);case DownloadCollection_Library():
return library_(_that);}
}
/// A variant of `map` that fallback to returning `null`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? mapOrNull<TResult extends Object?>({TResult? Function( DownloadCollection_Playlist value)?  playlist,TResult? Function( DownloadCollection_Catalog value)?  catalog,TResult? Function( DownloadCollection_Favorites value)?  favorites,TResult? Function( DownloadCollection_Library value)?  library_,}){
final _that = this;
switch (_that) {
case DownloadCollection_Playlist() when playlist != null:
return playlist(_that);case DownloadCollection_Catalog() when catalog != null:
return catalog(_that);case DownloadCollection_Favorites() when favorites != null:
return favorites(_that);case DownloadCollection_Library() when library_ != null:
return library_(_that);case _:
  return null;

}
}
/// A variant of `when` that fallback to an `orElse` callback.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeWhen<TResult extends Object?>({TResult Function( String playlistId)?  playlist,TResult Function( String? album,  String artist)?  catalog,TResult Function( String setName)?  favorites,TResult Function( String? query,  TrackSort sort)?  library_,required TResult orElse(),}) {final _that = this;
switch (_that) {
case DownloadCollection_Playlist() when playlist != null:
return playlist(_that.playlistId);case DownloadCollection_Catalog() when catalog != null:
return catalog(_that.album,_that.artist);case DownloadCollection_Favorites() when favorites != null:
return favorites(_that.setName);case DownloadCollection_Library() when library_ != null:
return library_(_that.query,_that.sort);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// As opposed to `map`, this offers destructuring.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case Subclass2(:final field2):
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult when<TResult extends Object?>({required TResult Function( String playlistId)  playlist,required TResult Function( String? album,  String artist)  catalog,required TResult Function( String setName)  favorites,required TResult Function( String? query,  TrackSort sort)  library_,}) {final _that = this;
switch (_that) {
case DownloadCollection_Playlist():
return playlist(_that.playlistId);case DownloadCollection_Catalog():
return catalog(_that.album,_that.artist);case DownloadCollection_Favorites():
return favorites(_that.setName);case DownloadCollection_Library():
return library_(_that.query,_that.sort);}
}
/// A variant of `when` that fallback to returning `null`
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? whenOrNull<TResult extends Object?>({TResult? Function( String playlistId)?  playlist,TResult? Function( String? album,  String artist)?  catalog,TResult? Function( String setName)?  favorites,TResult? Function( String? query,  TrackSort sort)?  library_,}) {final _that = this;
switch (_that) {
case DownloadCollection_Playlist() when playlist != null:
return playlist(_that.playlistId);case DownloadCollection_Catalog() when catalog != null:
return catalog(_that.album,_that.artist);case DownloadCollection_Favorites() when favorites != null:
return favorites(_that.setName);case DownloadCollection_Library() when library_ != null:
return library_(_that.query,_that.sort);case _:
  return null;

}
}

}

/// @nodoc


class DownloadCollection_Playlist extends DownloadCollection {
  const DownloadCollection_Playlist({required this.playlistId}): super._();
  

 final  String playlistId;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$DownloadCollection_PlaylistCopyWith<DownloadCollection_Playlist> get copyWith => _$DownloadCollection_PlaylistCopyWithImpl<DownloadCollection_Playlist>(this, _$identity);



@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is DownloadCollection_Playlist&&(identical(other.playlistId, playlistId) || other.playlistId == playlistId));
}


@override
int get hashCode {
    return Object.hash(runtimeType,playlistId);
}

@override
String toString() {
    return 'DownloadCollection.playlist(playlistId: $playlistId)';
}


}

/// @nodoc
abstract mixin class $DownloadCollection_PlaylistCopyWith<$Res> implements $DownloadCollectionCopyWith<$Res> {
  factory $DownloadCollection_PlaylistCopyWith(DownloadCollection_Playlist value, $Res Function(DownloadCollection_Playlist) _then) = _$DownloadCollection_PlaylistCopyWithImpl;
@useResult
$Res call({
 String playlistId
});




}
/// @nodoc
class _$DownloadCollection_PlaylistCopyWithImpl<$Res>
    implements $DownloadCollection_PlaylistCopyWith<$Res> {
  _$DownloadCollection_PlaylistCopyWithImpl(this._self, this._then);

  final DownloadCollection_Playlist _self;
  final $Res Function(DownloadCollection_Playlist) _then;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? playlistId = null,}) {
  return _then(DownloadCollection_Playlist(
playlistId: null == playlistId ? _self.playlistId : playlistId // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class DownloadCollection_Catalog extends DownloadCollection {
  const DownloadCollection_Catalog({this.album, required this.artist}): super._();
  

 final  String? album;
 final  String artist;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$DownloadCollection_CatalogCopyWith<DownloadCollection_Catalog> get copyWith => _$DownloadCollection_CatalogCopyWithImpl<DownloadCollection_Catalog>(this, _$identity);



@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is DownloadCollection_Catalog&&(identical(other.album, album) || other.album == album)&&(identical(other.artist, artist) || other.artist == artist));
}


@override
int get hashCode {
    return Object.hash(runtimeType,album,artist);
}

@override
String toString() {
    return 'DownloadCollection.catalog(album: $album, artist: $artist)';
}


}

/// @nodoc
abstract mixin class $DownloadCollection_CatalogCopyWith<$Res> implements $DownloadCollectionCopyWith<$Res> {
  factory $DownloadCollection_CatalogCopyWith(DownloadCollection_Catalog value, $Res Function(DownloadCollection_Catalog) _then) = _$DownloadCollection_CatalogCopyWithImpl;
@useResult
$Res call({
 String? album, String artist
});




}
/// @nodoc
class _$DownloadCollection_CatalogCopyWithImpl<$Res>
    implements $DownloadCollection_CatalogCopyWith<$Res> {
  _$DownloadCollection_CatalogCopyWithImpl(this._self, this._then);

  final DownloadCollection_Catalog _self;
  final $Res Function(DownloadCollection_Catalog) _then;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? album = freezed,Object? artist = null,}) {
  return _then(DownloadCollection_Catalog(
album: freezed == album ? _self.album : album // ignore: cast_nullable_to_non_nullable
as String?,artist: null == artist ? _self.artist : artist // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class DownloadCollection_Favorites extends DownloadCollection {
  const DownloadCollection_Favorites({required this.setName}): super._();
  

 final  String setName;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$DownloadCollection_FavoritesCopyWith<DownloadCollection_Favorites> get copyWith => _$DownloadCollection_FavoritesCopyWithImpl<DownloadCollection_Favorites>(this, _$identity);



@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is DownloadCollection_Favorites&&(identical(other.setName, setName) || other.setName == setName));
}


@override
int get hashCode {
    return Object.hash(runtimeType,setName);
}

@override
String toString() {
    return 'DownloadCollection.favorites(setName: $setName)';
}


}

/// @nodoc
abstract mixin class $DownloadCollection_FavoritesCopyWith<$Res> implements $DownloadCollectionCopyWith<$Res> {
  factory $DownloadCollection_FavoritesCopyWith(DownloadCollection_Favorites value, $Res Function(DownloadCollection_Favorites) _then) = _$DownloadCollection_FavoritesCopyWithImpl;
@useResult
$Res call({
 String setName
});




}
/// @nodoc
class _$DownloadCollection_FavoritesCopyWithImpl<$Res>
    implements $DownloadCollection_FavoritesCopyWith<$Res> {
  _$DownloadCollection_FavoritesCopyWithImpl(this._self, this._then);

  final DownloadCollection_Favorites _self;
  final $Res Function(DownloadCollection_Favorites) _then;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? setName = null,}) {
  return _then(DownloadCollection_Favorites(
setName: null == setName ? _self.setName : setName // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class DownloadCollection_Library extends DownloadCollection {
  const DownloadCollection_Library({this.query, required this.sort}): super._();
  

 final  String? query;
 final  TrackSort sort;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$DownloadCollection_LibraryCopyWith<DownloadCollection_Library> get copyWith => _$DownloadCollection_LibraryCopyWithImpl<DownloadCollection_Library>(this, _$identity);



@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is DownloadCollection_Library&&(identical(other.query, query) || other.query == query)&&(identical(other.sort, sort) || other.sort == sort));
}


@override
int get hashCode {
    return Object.hash(runtimeType,query,sort);
}

@override
String toString() {
    return 'DownloadCollection.library_(query: $query, sort: $sort)';
}


}

/// @nodoc
abstract mixin class $DownloadCollection_LibraryCopyWith<$Res> implements $DownloadCollectionCopyWith<$Res> {
  factory $DownloadCollection_LibraryCopyWith(DownloadCollection_Library value, $Res Function(DownloadCollection_Library) _then) = _$DownloadCollection_LibraryCopyWithImpl;
@useResult
$Res call({
 String? query, TrackSort sort
});




}
/// @nodoc
class _$DownloadCollection_LibraryCopyWithImpl<$Res>
    implements $DownloadCollection_LibraryCopyWith<$Res> {
  _$DownloadCollection_LibraryCopyWithImpl(this._self, this._then);

  final DownloadCollection_Library _self;
  final $Res Function(DownloadCollection_Library) _then;

/// Create a copy of DownloadCollection
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? query = freezed,Object? sort = null,}) {
  return _then(DownloadCollection_Library(
query: freezed == query ? _self.query : query // ignore: cast_nullable_to_non_nullable
as String?,sort: null == sort ? _self.sort : sort // ignore: cast_nullable_to_non_nullable
as TrackSort,
  ));
}


}

// dart format on
