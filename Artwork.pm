package Plugins::TIDAL::Artwork;

use strict;

use File::Spec::Functions qw(catfile);
use HTTP::Status qw(RC_MOVED_TEMPORARILY RC_NOT_FOUND);
use URI::Escape qw(uri_escape_utf8);

use Slim::Utils::Cache;
use Slim::Utils::Log;
use Plugins::TIDAL::API qw(DYNAMIC_TTL);

my $cache = Slim::Utils::Cache->new;
my $log = logger('plugin.tidal');

sub init {
	Slim::Web::Pages->addRawFunction(qr{^/plugins/TIDAL/playlistimage/}, \&_redirectPlaylist);

	require Slim::Web::ImageProxy;
	Slim::Web::ImageProxy->registerHandler(
		match => qr{^tidal/(?:artist/\d+|playlist/[0-9a-fA-F-]+)$},
		func  => sub {
			my ($url, $spec, $cb) = @_;
			my (undef, $type, $id) = split '/', $url;
			_artworkUrl($type, $id, $cb);
			return;
		},
	);
}

# Tracks and albums don't always include the artist's picture. Only ask
# TIDAL for the artist when the image is requested.
sub artistUrl {
	my ($class, $artist) = @_;

	return "/imageproxy/tidal/artist/$artist->{id}/image.jpg" if $artist->{id} && !$artist->{picture};

	return Plugins::TIDAL::API->getImageUrl({ picture => $artist->{picture} }, 'usePlaceholder', 'artist');
}

# Favorites and pins keep this URL, not the current image proxy key.
sub playlistUrl {
	my ($class, $playlist) = @_;

	my $uuid = $playlist->{uuid};
	my $image = Plugins::TIDAL::API->getImageUrl($playlist);
	return $image unless $uuid && $image && $image =~ /^https?:/;

	_remember($uuid, $image);

	return "/plugins/TIDAL/playlistimage/$uuid/image.jpg";
}

# Resolve the playlist before redirecting. The actual picture URL is the
# proxy cache key: an hourly key would lose the cached image when offline.
sub _redirectPlaylist {
	my ($httpClient, $response) = @_;

	my ($uuid, $file) = $response->request->uri->path =~ m{^/plugins/TIDAL/playlistimage/([0-9a-f-]+)/([^/]+)$}i;

	$response->content_length(0);
	if (!$uuid) {
		$response->code(RC_NOT_FOUND);
		return Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \'');
	}

	_artworkUrl('playlist', $uuid, sub {
		my $image = shift;

		# Keep the requested size (image_300x300_f.jpg).
		my ($location, $ttl) = $image
			? ('/imageproxy/' . uri_escape_utf8($image) . "/$file", DYNAMIC_TTL)
			: ('/html/images/playlists.png', 300);

		$response->code(RC_MOVED_TEMPORARILY);
		$response->header('Location' => $location);
		$response->header('Cache-Control' => "max-age=$ttl");
		Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \'');
	});
}

sub _artworkUrl {
	my ($type, $id, $cb) = @_;

	if ($type eq 'artist') {
		return $cb->() unless Plugins::TIDAL::API->getSomeUserId();

		return Plugins::TIDAL::Plugin::getAPIHandler()->getArtist(sub {
			my $artist = shift;

			# Don't cache a failed lookup as a missing picture.
			return $cb->() unless $artist->{id};

			my $image = Plugins::TIDAL::API->getImageUrl({ picture => $artist->{picture} }, undef, 'artist');
			$cb->($image || _artistPlaceholder());
		}, $id);
	}

	my $known = $cache->get("tidal_playlist_picture_$id");
	return $cb->($known->{image}) if $known && time() - $known->{time} < DYNAMIC_TTL;
	return $cb->($known && $known->{image}) unless Plugins::TIDAL::API->getSomeUserId();

	Plugins::TIDAL::Plugin::getAPIHandler()->playlistData(sub {
		my $playlist = shift;
		my $image = $playlist && $playlist->{uuid} && Plugins::TIDAL::API->getImageUrl($playlist);

		if ($image && $image =~ /^https?:/) {
			_remember($id, $image);
			return $cb->($image);
		}

		$log->warn("No picture from TIDAL for playlist $id" . ($known ? ', using the last known one' : ''));
		$cb->($known && $known->{image});
	}, $id);
}

sub _artistPlaceholder {
	my $class = 'Plugins::TIDAL::Plugin';
	return Slim::Utils::Misc::fileURLFromPath( catfile($class->_pluginDataFor('basedir'), 'HTML', 'EN', $class->_pluginDataFor('icon')) );
}

sub _remember {
	my ($uuid, $image) = @_;
	$cache->set("tidal_playlist_picture_$uuid", { image => $image, time => time() }, 86400 * 30);
}

1;
