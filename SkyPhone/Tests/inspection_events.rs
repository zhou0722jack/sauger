
// Appended only to the offline test copy so the fixture can inspect private
// control events without exposing a queue or event payloads in production.
#[cfg(test)]
impl EventEmitterTestFixture {
    pub(crate) fn assert_inspection_round(&self, first: bool, direction: DhOrientation) {
        let mut events = self.events.try_iter();
        if first {
            for expected in [DhConnectionPhase::OpeningInput, DhConnectionPhase::CapturingScreenshot] {
                assert!(matches!(events.next(), Some(EventMessage::Phase { phase, .. }) if phase == expected));
            }
        }
        let Some(EventMessage::DisplayGeometry(geometry)) = events.next() else {
            panic!("missing verified orientation");
        };
        assert_eq!(geometry.orientation, direction as u32);
        assert_eq!(geometry.non_flat_orientation, direction as u32);
        let Some(EventMessage::Screenshot { dimensions, .. }) = events.next() else {
            panic!("missing synthetic PNG");
        };
        assert_eq!((dimensions.width,dimensions.height), (geometry.pixel_width,geometry.pixel_height));
        assert!(events.next().is_none(), "unexpected readiness or extra event");
    }
}
