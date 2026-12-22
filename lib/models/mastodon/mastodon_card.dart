import 'package:bluesky/app_bsky_embed_record.dart';
import 'package:bluesky/app_bsky_embed_recordwithmedia.dart';
import 'package:bluesky/app_bsky_feed_defs.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:sky_bridge/database.dart';
import 'package:sky_bridge/util.dart';

part 'mastodon_card.g.dart';

/// Represents a rich preview card that is generated using OpenGraph tags
/// from a URL.
@JsonSerializable()
class MastodonCard {
  /// Constructs an instance of [MastodonCard].
  MastodonCard({
    required this.url,
    required this.title,
    required this.description,
    required this.type,
    required this.authorName,
    required this.authorUrl,
    required this.providerName,
    required this.providerUrl,
    required this.html,
    required this.width,
    required this.height,
    required this.embedUrl,
    this.image,
    this.blurhash,
  });

  /// Converts JSON into a [MastodonCard] instance.
  factory MastodonCard.fromJson(Map<String, dynamic> json) =>
      _$MastodonCardFromJson(json);

  /// Converts the [MastodonCard] to JSON.
  Map<String, dynamic> toJson() => _$MastodonCardToJson(this);

  /// Constructs a potential [MastodonCard] from a [UPostViewEmbed].
  static Future<MastodonCard?> fromEmbed(UPostViewEmbed? embed) async {
    return embed?.when(
      embedRecordView: (record) => embedViewRecordToCard(record),
      embedExternalView: (embed) {
        final external = embed.external;
        return MastodonCard(
          url: external.uri,
          title: external.title,
          description: external.description,
          type: CardType.link,
          authorName: '',
          authorUrl: '',
          providerName: '',
          providerUrl: '',
          html: '',
          width: external.thumb != null ? 864 : 0,
          height: external.thumb != null ? 432 : 0,
          embedUrl: external.thumb ?? '',
          image: external.thumb ?? '',
        );
      },
      embedImagesView: (_) => null,
      embedRecordWithMediaView: (record) => embedViewRecordToCard(record.record),
      embedVideoView: (_) => null,
      embedGalleryView: (_) => null,
      unknown: (_) => null,
    );
  }

  /// Constructs a potential [MastodonCard] from a [EmbedRecordView].
  /// This is used to construct 'fake' quote posts by abusing embed cards.
  static Future<MastodonCard?> embedViewRecordToCard(
    EmbedRecordView record,
  ) async {
    // Get the fallback URL for the avatar.
    final base = env.getOrElse(
      'SKYBRIDGE_BASEURL',
      () => throw Exception('SKYBRIDGE_BASEURL not set!'),
    );

    // Get the database record for the post.
    print('[DEBUG embedViewRecordToCard] record.record type=${record.record.runtimeType}');
    final dbRecord = await embedPostToDatabase(record.record);
    if (dbRecord == null) {
      print('[DEBUG embedViewRecordToCard] dbRecord is null — embedPostToDatabase returned null');
      return null;
    }
    print('[DEBUG embedViewRecordToCard] dbRecord.id=${dbRecord.id}');

    var title = 'Quote Post';
    var handle = '@unknown.bsky.social';
    var description = '';
    var clickableUrl = base;

    // Ivory expects an image to render a card so we pass a 1x1 transparent
    // image as fallback. If the quoted post has media, we use its thumbnail.
    var quoteImage = 'https://$base/1px.png';
    var imageWidth = 1000;
    var imageHeight = 1;
    var authorAvatar = '';

    // Get any data we need from the post's record.
    record.record.when(
      embedRecordViewRecord: (post) {
        handle = post.author.handle;
        authorAvatar = post.author.avatar ?? '';
        title = 'Quote Post - (@$handle) \n ${post.value['text']}';
        description = post.value['text'] as String? ?? '';
        clickableUrl = 'https://$base/@$handle/${dbRecord.id}';
        print('[DEBUG embedViewRecordToCard] handle=$handle clickableUrl=$clickableUrl');

        // Extract links from facets if no embeds
        String? linkUrl;
        final facets = post.value['facets'] as List?;
        if (facets != null && facets.isNotEmpty) {
          for (final facet in facets) {
            final features = facet['features'] as List?;
            if (features != null) {
              for (final feature in features) {
                if (feature['\$type'] == 'app.bsky.richtext.facet#link') {
                  linkUrl = feature['uri'] as String?;
                  break;
                }
              }
              if (linkUrl != null) break;
            }
          }
        }

        // Extract thumbnail from the quoted post's embeds if available.
        final embeds = post.embeds;
        if (embeds != null && embeds.isNotEmpty) {
          final firstEmbed = embeds.first;
          firstEmbed.when(
            embedImagesView: (imagesView) {
              if (imagesView.images.isNotEmpty) {
                quoteImage = imagesView.images.first.thumb;
                imageWidth = 864;
                imageHeight = 432;
              }
            },
            embedExternalView: (externalView) {
              final thumb = externalView.external.thumb;
              if (thumb != null) {
                quoteImage = thumb;
                imageWidth = 864;
                imageHeight = 432;
              }
            },
            embedRecordView: (_) {},
            embedRecordWithMediaView: (rwm) {
              switch (rwm.media) {
                case UEmbedRecordWithMediaViewMediaEmbedImagesView(:final data):
                  if (data.images.isNotEmpty) {
                    quoteImage = data.images.first.thumb;
                    imageWidth = 864;
                    imageHeight = 432;
                  }
                case UEmbedRecordWithMediaViewMediaEmbedExternalView(:final data):
                  final thumb = data.external.thumb;
                  if (thumb != null) {
                    quoteImage = thumb;
                    imageWidth = 864;
                    imageHeight = 432;
                  }
                case UEmbedRecordWithMediaViewMediaEmbedVideoView(:final data):
                  final thumb = data.thumbnail;
                  if (thumb != null) {
                    quoteImage = thumb;
                    imageWidth = 864;
                    imageHeight = 432;
                  }
                default:
                  break;
              }
            },
            embedVideoView: (videoView) {
              final thumb = videoView.thumbnail;
              if (thumb != null) {
                quoteImage = thumb;
                imageWidth = 864;
                imageHeight = 432;
              }
            },
            embedGalleryView: (_) {},
            unknown: (_) {},
          );
        }
        
        // If link found in facets but no media, use it for the card
        if (linkUrl != null && quoteImage == 'https://$base/1px.png') {
          print('[DEBUG embedViewRecordToCard] Found link in facets: $linkUrl');
          // Store link to be processed later
          description = '$description\n[LINK:$linkUrl]';
        }
      },
      embedRecordViewNotFound: (_) {},
      embedRecordViewBlocked: (_) {},
      embedRecordViewDetached: (_) {},
      generatorView: (_) {},
      listView: (_) {},
      labelerView: (_) {},
      starterPackViewBasic: (_) {},
      unknown: (_) {},
    );

    final result = MastodonCard(
      url: clickableUrl,
      title: title,
      description: description,
      type: CardType.link,
      authorName: handle,
      authorUrl: authorAvatar,
      providerName: '',
      providerUrl: '',
      html: '',
      width: imageWidth,
      height: imageHeight,
      embedUrl: quoteImage,
      image: quoteImage,
    );
    print('[DEBUG card-built] url=${result.url} image=${result.image} width=${result.width} height=${result.height}');
    return result;
  }

  /// Location of linked resource.
  final String url;

  /// Title of the linked resource.
  final String title;

  /// Description of preview.
  final String description;

  /// The type of the preview card.
  final CardType type;

  /// The author of the original resource.
  @JsonKey(name: 'author_name')
  final String authorName;

  /// A link to the author of the original resource.
  @JsonKey(name: 'author_url')
  final String authorUrl;

  /// The provider of the original resource.
  @JsonKey(name: 'provider_name')
  final String providerName;

  /// A link to the provider of the original resource.
  @JsonKey(name: 'provider_url')
  final String providerUrl;

  /// HTML to be used for generating the preview card.
  final String html;

  ///The width of the preview card, in pixels.
  final int width;

  /// The height of the preview card, in pixels.
  final int height;

  /// The preview thumbnail for the resource.
  final String? image;

  /// Used for photo embeds, instead of custom [html].
  @JsonKey(name: 'embed_url')
  final String embedUrl;

  /// A hash computed by the BlurHash algorithm, for generating colorful
  /// preview thumbnails when media has not been downloaded yet.
  final String? blurhash;
}

/// The type of the preview card.
enum CardType {
  /// A link preview card.
  @JsonValue('link')
  link,

  /// A photo preview card.
  @JsonValue('photo')
  photo,

  /// A video preview card.
  @JsonValue('video')
  video,

  /// A rich iFrame preview card (never used).
  @JsonValue('rich')
  rich,
}
