import Testing
@testable import ToccataCore

@Test func gallerySeekRejectsAnotherOccurrenceOfTheSameSong() throws {
    let song = try #require(SampleLibrary.queue.first)
    var queue = PlaybackQueue(songs: [song, song])
    let id = try #require(queue.currentEntry).id
    let seek = try #require(GalleryPlaybackSeek(
        entryID: id, position: 23.375, duration: song.duration
    ))
    let target = try #require(seek.target(in: queue, duration: song.duration))
    queue.seek(to: target)
    #expect(queue.position == 23.375)

    queue.next()
    #expect(queue.current?.id == song.id)
    #expect(seek.target(in: queue, duration: song.duration) == nil)
    #expect(queue.position == 0)
}

@Test func gallerySeekBoundsInputAndDisablesUnknownDurations() throws {
    let song = try #require(SampleLibrary.queue.first)
    let queue = PlaybackQueue(songs: [song])
    let id = try #require(queue.currentEntry).id

    #expect(GalleryPlaybackSeek(entryID: id, position: .nan, duration: song.duration) == nil)
    #expect(GalleryPlaybackSeek(entryID: id, position: 20, duration: 0) == nil)
    #expect(GalleryPlaybackSeek(entryID: id, position: 20, duration: .infinity) == nil)
    #expect(GalleryPlaybackSeek(entryID: id, position: -5, duration: song.duration)?.target(in: queue, duration: song.duration) == 0)
    #expect(GalleryPlaybackSeek(
        entryID: id, position: song.duration + 30, duration: song.duration + 20
    )?.target(in: queue, duration: song.duration) == song.duration)
}

@Test(arguments: [0, 180])
func gallerySeekUsesLiveDurationAtCommit(catalog: Int) throws {
    let song = Song(album: SampleLibrary.queue[0].album,
                    track: .init(number: 1, title: "Longer audio", duration: catalog))
    let queue = PlaybackQueue(songs: [song])
    let id = try #require(queue.currentEntry).id
    let seek = try #require(GalleryPlaybackSeek(entryID: id, position: 190, duration: 200))
    #expect(seek.target(in: queue, duration: 200) == 190)
    #expect(seek.target(in: queue, duration: 185) == 185)
    #expect(seek.target(in: queue, duration: 0) == nil)
}
