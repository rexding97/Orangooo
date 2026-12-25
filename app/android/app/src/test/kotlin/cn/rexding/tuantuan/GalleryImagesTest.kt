package cn.rexding.tuantuan

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class GalleryImagesTest {
    private fun id(authority: String?, path: String, user: Int = 0) =
        GalleryImages.mediaId(authority, path.split('/'), user)

    @Test
    fun recognisesPhotosInTheLocalGallery() {
        assertEquals(123L, id("media", "external/images/media/123"))
        assertEquals(123L, id("0@media", "external_primary/images/media/123"))
        assertEquals(33L, id("media", "picker/0/com.android.providers.media.photopicker/media/33"))
    }

    @Test
    fun refusesAnythingItCannotBeSureAbout() {
        assertNull(id("media", "picker/0/com.google.android.apps.photos.cloudpicker/media/33"))
        assertNull(id("media", "picker/10/com.android.providers.media.photopicker/media/33"))
        assertNull(id("10@media", "external/images/media/123"))
        assertNull(id("media", "external/video/media/123"))
        assertNull(id("media", "external/images/media/abc"))
        assertNull(id("com.miui.gallery.open", "external/images/media/123"))
        assertNull(id(null, "external/images/media/123"))
    }
}
