import 'dart:io';

import 'package:atproto/core.dart' as at;
import 'package:bluesky/app_bsky_feed_defs.dart' show PostView;
import 'package:bluesky/bluesky.dart' as bsky;
import 'package:dart_frog/dart_frog.dart';
import 'package:orm/orm.dart' show PrismaUnion;
import 'package:sky_bridge/auth.dart';
import 'package:sky_bridge/database.dart';
import 'package:sky_bridge/models/forms/new_post_form.dart';
import 'package:sky_bridge/models/mastodon/mastodon_post.dart';
import 'package:sky_bridge/src/generated/prisma/prisma.dart';
import 'package:sky_bridge/util.dart';

/// Bluesky only accepts an edit within 5 minutes (and 30 seconds) of the
/// post being indexed. We stop a little earlier to leave room for network
/// latency and small clock differences.
const _editWindow = Duration(minutes: 5);

/// Obtain information about a post, edit it, or delete it.
/// GET    /api/v1/statuses/:id HTTP/1.1
/// PUT    /api/v1/statuses/:id HTTP/1.1
/// DELETE /api/v1/statuses/:id HTTP/1.1
/// See: https://docs.joinmastodon.org/methods/statuses/#get
Future<Response> onRequest(RequestContext context, String id) async {
  // If the id is not a number we return 404 for now.
  if (int.tryParse(id) == null) {
    return Response(statusCode: HttpStatus.notFound);
  }

  // Editing has its own flow (it needs the raw record, not just a view).
  if (context.request.method == HttpMethod.put) {
    return _editStatus(context, id);
  }

  // Construct bluesky connection.
  // Get a bluesky connection/session from the a provided bearer token.
  // If the token is invalid, bail out and return an error.
  final bluesky = await blueskyFromContext(context);
  if (bluesky == null) return authError();

  // Get the post from the database.
  // If the post is not in the database we return 404.
  final idNumber = BigInt.parse(id);
  final postRecord = await db.postRecord.findUnique(
    where: PostRecordWhereUniqueInput(id: idNumber),
  );
  if (postRecord == null) return Response(statusCode: HttpStatus.notFound);

  // Get the post from bluesky, we assume we already know the post exists
  // and don't bother adding to the database or anything.
  final uri = at.AtUri.parse(postRecord.uri!);
  final response = await bluesky.feed.getPosts(uris: [uri]);
  final post = response.data.posts.first;

  final mastodonPost = await databaseTransaction(
    () => MastodonPost.fromBlueSkyPost(post),
  );

  // Process replies.
  final processedPost = await processParentPosts(bluesky, [mastodonPost]);

  if (context.request.method == HttpMethod.get) {
    return threadedJsonResponse(
      body: processedPost.first,
    );
  } else if (context.request.method == HttpMethod.delete) {
    // Delete the post from bluesky.
    // Use the repo/collection/rkey format for compatibility
    await bluesky.atproto.repo.deleteRecord(
      repo: uri.hostname,
      collection: uri.collection.toString(),
      rkey: uri.rkey,
    );

    return threadedJsonResponse(
      body: processedPost.first,
    );
  } else {
    return Response(statusCode: HttpStatus.methodNotAllowed);
  }
}

/// Edit a post.
/// PUT /api/v1/statuses/:id HTTP/1.1
/// See: https://docs.joinmastodon.org/methods/statuses/#edit
///
/// Bluesky edits are a plain update of the existing `app.bsky.feed.post`
/// record. Its rules are stricter than Mastodon's: one edit, within five
/// minutes, and only the text (and language) can change. Images, videos,
/// quotes and link cards stay as they are, so `media_ids` and alt text
/// updates sent by the client are ignored.
Future<Response> _editStatus(RequestContext context, String id) async {
  final session = await sessionFromContext(context);
  if (session == null) return authError();
  final bluesky = bsky.Bluesky.fromSession(session);

  final idNumber = BigInt.parse(id);
  final postRecord = await db.postRecord.findUnique(
    where: PostRecordWhereUniqueInput(id: idNumber),
  );
  if (postRecord == null) return Response(statusCode: HttpStatus.notFound);

  final uri = at.AtUri.parse(postRecord.uri!);
  if (uri.hostname != session.did) {
    return _error(HttpStatus.forbidden, 'You can only edit your own posts.');
  }

  final current = await _fetchPost(bluesky, uri);
  if (current == null) return Response(statusCode: HttpStatus.notFound);

  // Bluesky rejects late edits silently on its side, so refuse them here
  // instead of changing the record and leaving the app out of sync.
  final age = DateTime.now().toUtc().difference(current.indexedAt.toUtc());
  if (age > _editWindow) {
    return _error(
      HttpStatus.unprocessableEntity,
      'Bluesky only allows editing a post within 5 minutes of publishing.',
    );
  }

  final request = context.request;
  final type = request.headers[HttpHeaders.contentTypeHeader] ?? '';
  Map<String, dynamic> body;
  if (type.contains('application/json')) {
    body = await request.json() as Map<String, dynamic>;
  } else {
    body = (await request.formData()).fields.cast<String, dynamic>();
  }

  // Nothing to do without a new text: don't use up the single edit.
  if (!body.containsKey('status')) {
    return _respond(bluesky, current);
  }

  final form = NewPostForm.fromJson(body);
  final newText = form.status?.value ?? '';

  final existing = await bluesky.atproto.repo.getRecord(
    repo: uri.hostname,
    collection: uri.collection.toString(),
    rkey: uri.rkey,
  );
  final updated = Map<String, dynamic>.from(existing.data.value);

  // Only the text counts as a change. Ivory may resend the same text when
  // only an image description was edited, and Bluesky allows a single edit.
  if (updated['text'] == newText) {
    return _respond(bluesky, current);
  }

  if (newText.trim().isEmpty && updated['embed'] == null) {
    return _error(HttpStatus.unprocessableEntity, 'The post cannot be empty.');
  }

  final facets = form.status == null
      ? <Map<String, dynamic>>[]
      : await form.status!.entities.toFacets();

  updated['text'] = newText;
  if (facets.isEmpty) {
    updated.remove('facets');
  } else {
    updated['facets'] = facets;
  }
  if (form.language != null) {
    updated['langs'] = [form.language];
  }

  String? newCidFromPut;
  try {
    final result = await bluesky.atproto.repo.putRecord(
      repo: uri.hostname,
      collection: uri.collection.toString(),
      rkey: uri.rkey,
      record: updated,
    );
    newCidFromPut = result.data.cid.toString();
  } catch (e) {
    print('Edit rejected by Bluesky for ${uri.toString()}: $e');
    return _error(
      HttpStatus.unprocessableEntity,
      'Bluesky rejected the edit.',
    );
  }

  // The AppView needs a moment to index the edit: wait for the new version.
  var latest = current;
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final fetched = await _fetchPost(bluesky, uri);
    if (fetched == null) continue;
    latest = fetched;
    if (fetched.cid != current.cid) break;
  }
  final result = latest;
  final indexed = result.cid != current.cid;

  // An edit changes the record's CID, but SkyBridge identifies posts by CID.
  // Point the existing ID at the new CID so the client sees the same post,
  // edited, rather than a brand new one.
  if (indexed) await _rebindCid(idNumber, result.cid);

  final mastodonPost = await databaseTransaction(
    () => MastodonPost.fromBlueSkyPost(result),
  );

  // Edit not indexed yet: the response still shows the old text, but keep the
  // ID stable for when the new version shows up in timelines.
  if (!indexed && newCidFromPut != null) {
    await _rebindCid(idNumber, newCidFromPut);
  }

  final processed = await processParentPosts(bluesky, [mastodonPost]);
  return threadedJsonResponse(body: processed.first);
}

/// Builds the response for a post without modifying anything.
Future<Response> _respond(bsky.Bluesky bluesky, PostView post) async {
  final mastodonPost = await databaseTransaction(
    () => MastodonPost.fromBlueSkyPost(post),
  );
  final processed = await processParentPosts(bluesky, [mastodonPost]);
  return threadedJsonResponse(body: processed.first);
}

/// Fetches the current AppView version of a post, or null if unavailable.
Future<PostView?> _fetchPost(bsky.Bluesky bluesky, at.AtUri uri) async {
  try {
    final response = await bluesky.feed.getPosts(uris: [uri]);
    return response.data.posts.firstOrNull;
  } catch (_) {
    return null;
  }
}

/// Makes the stored post [id] point to [cid]. Never throws: the worst case
/// is that an edited post shows up under a new ID.
Future<void> _rebindCid(BigInt id, String cid) async {
  try {
    await db.postRecord.update(
      where: PostRecordWhereUniqueInput(id: id),
      data: PrismaUnion.$1(
        PostRecordUpdateInput(cid: PrismaUnion.$1(cid)),
      ),
    );
  } catch (e) {
    print('Could not link edited post $id to its new CID: $e');
  }
}

Response _error(int statusCode, String message) {
  return Response.json(statusCode: statusCode, body: {'error': message});
}
